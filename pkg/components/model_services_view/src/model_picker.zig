//! Discovery picker. The provider snapshot is authoritative for selected models;
//! only purpose edits for unselected candidates live locally until they are added.
const std = @import("std");
const ui = @import("zigui_ui");
const view = @import("root.zig");
const Locale = view.Locale;
const catalog = @import("catalog.zig");
const Purpose = view.Purpose;
const purposes = std.enums.values(Purpose);

pub const Intent = union(enum) {
    toggle: struct { index: usize, purpose: Purpose, add: bool },
    bulk: bool,
    purpose: struct { index: usize, purpose: Purpose },
};

const row_height = 32;
const control_height = 24;
const Record = struct {
    /// Positions in this array have two uses: drafts are indexed by candidate,
    /// and order gives the candidate index for a position in the sorted list.
    draft: ?Purpose = null,
    order: usize = 0,
    folded: bool = false, // Used only at the start of a sorted group.
};
const TypeMenu = struct { index: usize, anchor: ui.Id };

pub const State = struct {
    gpa: std.mem.Allocator,
    is_open: bool = false,
    candidates: []const []const u8 = &.{},
    query: ui.EditBuffer,
    filter: ?Purpose = null,
    records: []Record = &.{},
    menu: ?TypeMenu = null,
    allocation_failed: bool = false,
    classify: *const fn ([]const u8) Purpose = catalog.defaultPurpose,
    group: *const fn ([]const u8) []const u8 = catalog.defaultGroup,

    pub fn init(gpa: std.mem.Allocator) State {
        return .{ .gpa = gpa, .query = .init(gpa) };
    }

    pub fn deinit(self: *State) void {
        self.query.deinit();
        self.gpa.free(self.records);
        self.* = undefined;
    }

    /// The host owns the candidate slice and its strings until close or the next open.
    /// Original candidate indices are preserved in every intent.
    pub fn open(self: *State, models: []const []const u8, classify: *const fn ([]const u8) Purpose, group: *const fn ([]const u8) []const u8) void {
        self.close();
        self.is_open = true;
        self.classify = classify;
        self.group = group;
        self.records = self.gpa.alloc(Record, models.len) catch {
            self.allocation_failed = true;
            return;
        };
        self.candidates = models;
        for (self.records, 0..) |*record, i| record.* = .{ .order = i };
        std.mem.sort(Record, self.records, self, struct {
            fn less(state: *State, a: Record, b: Record) bool {
                const left = state.candidates[a.order];
                const right = state.candidates[b.order];
                return switch (std.mem.order(u8, state.group(left), state.group(right))) {
                    .lt => true,
                    .gt => false,
                    .eq => a.order < b.order,
                };
            }
        }.less);
    }

    pub fn close(self: *State) void {
        self.is_open = false;
        self.candidates = &.{};
        self.gpa.free(self.records);
        self.records = &.{};
        self.query.setText("") catch unreachable;
        self.filter = null;
        self.menu = null;
        self.allocation_failed = false;
    }

    /// Resolves against the supplied snapshot, not the last frame's presentation.
    pub fn editFor(self: *const State, p: catalog.Provider, index: usize) catalog.ModelEdit {
        const id = self.candidates[index];
        return .{ .id = id, .purpose = if (p.model(id)) |saved| saved.settings.purpose else self.records[index].draft orelse self.classify(id) };
    }

    /// Bulk scope is search + purpose; collapsing a group only affects presentation.
    pub fn shown(self: *const State, p: catalog.Provider, index: usize) bool {
        if (index >= self.candidates.len or !matches(self.candidates[index], self.needle())) return false;
        return if (self.filter) |kind| self.editFor(p, index).purpose == kind else true;
    }

    pub fn draw(self: *State, c: *ui.Context, locale: Locale, p: catalog.Provider, blocked: bool, failure: ?[]const u8) ?Intent {
        const was_open = self.is_open;
        const popup = ui.dialog(c, "model-picker", &self.is_open, .{
            .w = @min(640, @max(0, c.size.w - 16)),
            .h = @min(632, @max(0, c.size.h - 16)),
        }) orelse {
            if (was_open) self.close();
            return null;
        };
        const result = self.contents(c, locale, p, blocked, failure, popup);
        popup.end(); // The purpose menu handles its own Escape before the dialog.
        if (!self.is_open) {
            self.close();
            return null;
        }
        return result;
    }

    fn needle(self: *const State) []const u8 {
        return std.mem.trim(u8, self.query.text(), " \t");
    }

    fn contents(self: *State, c: *ui.Context, l: Locale, p: catalog.Provider, blocked: bool, failure: ?[]const u8, popup: anytype) ?Intent {
        const heading = t(l, "Pick models", "挑选模型");
        popup.setName(heading);
        _ = popup.panel.p(10).gap(6);
        {
            const title = ui.div(c).wFull().gap(2).shrink(0);
            defer title.end();
            ui.text(c, heading, .{ .size = 16, .weight = .semibold });
            const explainer = localizedFormat(
                c,
                l,
                "Found {d}. + adds, − removes. Changes save immediately; other models stay unchanged.",
                "发现 {d} 个；点 + 添加，点 − 移除。即时保存，不改动本次目录之外的模型。",
                .{self.candidates.len},
            );
            ui.text(c, explainer, .{ .size = 12, .color = c.theme.muted, .wrap = true });
        }

        // One status per candidate, shared by the bulk control, tabs, rows and footer.
        // These are draw-only; intents and the host's bulk scope never borrow this memory.
        const values = c.alloc().alloc(RowValue, self.candidates.len) catch @panic("model picker rows");
        var picked: usize = 0;
        var counts: [purposes.len]usize = @splat(0);
        var hits: usize = 0;
        var intent: ?Intent = null;
        const search_failed = search: {
            const search_row = ui.div(c).row().wFull().gap(5).itemsCenter().shrink(0);
            defer search_row.end();
            const failed = self.searchField(c, l);
            var all_picked = true;
            var removable = false;
            var visible: usize = 0;
            const query = self.needle();
            for (self.candidates, self.records, values) |id, *record, *value| {
                const model = p.model(id);
                const selected = model != null;
                if (selected) record.draft = null;
                value.* = .{
                    .purpose = if (model) |saved| saved.settings.purpose else record.draft orelse self.classify(id),
                    .selected = selected,
                    .manual = if (model) |saved| !saved.synced else false,
                    .matches = matches(id, query),
                };
                picked += @intFromBool(selected);
                if (!value.matches) continue;
                hits += 1;
                counts[@backingInt(value.purpose)] += 1;
                if (!value.in(self.filter)) continue;
                visible += 1;
                all_picked = all_picked and selected;
                removable = removable or (selected and !value.manual);
            }
            const remove = visible != 0 and all_picked;
            const bulk = if (remove) t(l, "Remove all", "全部移除") else t(l, "Add all", "全部添加");
            if (control(c, "bulk", bulk, bulk, .{ .outline = true, .disabled = blocked or visible == 0 or (remove and !removable) }).clicked) {
                intent = .{ .bulk = !remove };
            }
            break :search failed;
        };
        self.tabs(c, l, hits, counts);
        if (self.list(c, l, values, blocked)) |action| intent = action;

        const local_failure: ?[]const u8 = if (self.allocation_failed or search_failed) t(l, "Not enough memory.", "内存不足。") else null;
        if (failure orelse local_failure) |message| {
            const notice = ui.div(c).wFull().maxH(48).shrink(0).scrollY().px(6).py(3)
                .rounded(c.theme.radius).border(c.theme.accent, c.theme.controls.stroke);
            defer notice.end();
            ui.text(c, message, .{ .size = 12, .wrap = true });
        }
        {
            const footer = ui.div(c).row().wFull().h(control_height).shrink(0).justifyEnd().itemsCenter().gap(5);
            defer footer.end();
            ui.text(c, localizedFormat(c, l, "Selected {d}", "已选 {d} 个", .{picked}), .{ .size = 12, .color = c.theme.muted });
            if (ui.iconButton(c, "close", t(l, "Close", "关闭"), .close, .{ .size = control_height }).clicked) {
                popup.dismiss();
                return null;
            }
        }
        if (self.menu) |menu| {
            if (self.purposeMenu(c, l, menu, values[menu.index], blocked)) |action| intent = action;
        }
        if (self.menu == null and (c.focus == 0 or !c.focusWithin(popup.panel.id()))) {
            c.setFocus(c.preferredFocusWithin(popup.panel.id()) orelse 0);
        }
        return intent;
    }

    fn searchField(self: *State, c: *ui.Context, l: Locale) bool {
        const box = ui.div(c).row().w(0).grow(1).minW(0).h(28).itemsCenter().px(5).clip()
            .rounded(c.theme.radius).border(c.theme.border, c.theme.controls.stroke);
        defer box.end();
        ui.icon(c, .search, null);
        const field = ui.div(c).w(0).grow(1).minW(0);
        defer field.end();
        const label = t(l, "Search models…", "搜索模型…");
        const gap = c.theme.controls.gap;
        c.theme.controls.gap = 3;
        defer c.theme.controls.gap = gap;
        return ui.textField(c, label, &self.query, .{ .key = "query", .placeholder = label, .inset = true }).failure != null;
    }

    fn tabs(self: *State, c: *ui.Context, l: Locale, hits: usize, counts: [purposes.len]usize) void {
        c.key("purpose-tabs");
        const tabs_row = ui.div(c).row().wFull().h(control_height).gap(3).itemsCenter().shrink(0).scrollX();
        defer tabs_row.end();
        for (0..purposes.len + 1) |slot| {
            const kind: ?Purpose = if (slot == 0) null else purposes[slot - 1];
            const name = if (kind) |value| purposeLabel(l, value) else t(l, "All", "全部");
            const count = if (kind) |value| counts[@backingInt(value)] else hits;
            const label = format(c, "{s} {d}", .{ name, count });
            const current = self.filter == kind;
            if (control(c, if (kind) |value| @tagName(value) else "all", label, label, .{
                .outline = current,
                .selected = current,
                .disabled = count == 0 and !current and kind != null,
            }).clicked) self.filter = kind;
        }
    }

    fn list(self: *State, c: *ui.Context, l: Locale, values: []const RowValue, blocked: bool) ?Intent {
        c.key("candidate-list");
        const viewport = ui.div(c).wFull().h(0).grow(1).scrollY();
        defer viewport.end();
        c.node(viewport.index).semantic = .list;
        const searching = self.needle().len != 0;
        var intent: ?Intent = null;
        var any = false;
        var start: usize = 0;
        while (start < self.records.len) {
            const group = self.group(self.candidates[self.records[start].order]);
            var end = start;
            var count: usize = 0;
            while (end < self.records.len) : (end += 1) {
                const i = self.records[end].order;
                if (!std.mem.eql(u8, group, self.group(self.candidates[i]))) break;
                count += @intFromBool(values[i].in(self.filter));
            }
            defer start = end;
            if (count == 0) continue;
            if (any) ui.divider(c);
            any = true;
            const folded = !searching and self.records[start].folded;
            if (groupHeader(c, l, group, count, folded, searching)) self.records[start].folded = !folded;
            if (folded) continue;
            for (self.records[start..end]) |record| {
                const i = record.order;
                if (!values[i].in(self.filter)) continue;
                ui.divider(c);
                if (self.row(c, l, i, values[i], blocked)) |action| intent = action;
            }
        }
        if (!any) {
            const empty = ui.div(c).sizeFull().center();
            defer empty.end();
            ui.text(c, if (self.candidates.len == 0) t(l, "No models found", "未发现模型") else t(l, "No matching models", "没有匹配的模型"), .{ .size = 12, .color = c.theme.muted });
        }
        return intent;
    }

    fn row(self: *State, c: *ui.Context, l: Locale, i: usize, value: RowValue, blocked: bool) ?Intent {
        const id = self.candidates[i];
        c.keyInt(i);
        const box = ui.div(c).row().wFull().h(row_height).px(5).gap(4).itemsCenter().shrink(0);
        defer box.end();
        c.node(box.index).semantic = .list_item;
        if (value.selected) _ = box.bg(c.theme.surface_hover);
        {
            const label = ui.div(c).w(0).grow(1).minW(0).clip();
            defer label.end();
            ui.text(c, id, .{ .size = 13, .mono = true, .truncate = true });
        }
        const kind = purposeLabel(l, value.purpose);
        const type_name = localizedFormat(c, l, "{s} type: {s}", "{s} 类型：{s}", .{ id, kind });
        const trigger = control(c, "purpose", kind, type_name, .{
            .width = 94,
            .icon = .chevron_down,
            .disabled = blocked,
        });
        if (trigger.clicked) self.menu = .{ .index = i, .anchor = trigger.id };
        {
            const mark = ui.div(c).row().w(48).shrink(0).justifyCenter().itemsCenter();
            defer mark.end();
            if (value.selected) ui.text(c, if (value.manual) t(l, "Manual", "手工") else t(l, "Selected", "已选"), .{
                .size = 11,
                .color = if (value.manual) c.theme.muted else c.theme.accent,
            });
        }
        const label = if (value.manual)
            localizedFormat(c, l, "Remove manual model {s} from the model list", "请在模型列表移除手工模型 {s}", .{id})
        else if (value.selected)
            localizedFormat(c, l, "Remove model {s}", "移除模型 {s}", .{id})
        else
            localizedFormat(c, l, "Add model {s}", "添加模型 {s}", .{id});
        if (ui.iconButton(c, "toggle", label, if (value.selected) .minus else .plus, .{
            .size = control_height,
            .disabled = blocked or value.manual,
        }).clicked) return .{ .toggle = .{ .index = i, .purpose = value.purpose, .add = !value.selected } };
        return null;
    }

    fn purposeMenu(self: *State, c: *ui.Context, l: Locale, menu: TypeMenu, value: RowValue, blocked: bool) ?Intent {
        var menu_open = !blocked and c.hasNode(menu.anchor);
        const inset: f32 = 4;
        const popup = ui.menu(c, "purpose-menu", &menu_open, menu.anchor, .{
            .w = 138,
            .h = @min(c.size.h, purposes.len * control_height + 2 * inset),
        }) orelse {
            self.menu = null;
            return null;
        };
        popup.setName(t(l, "Model type", "模型类型"));
        _ = popup.panel.p(inset).gap(0).scrollY();
        var action: ?Intent = null;
        var ids: [purposes.len]ui.Id = undefined;
        var focused: ?usize = null;
        for (purposes, 0..) |kind, index| {
            const label = purposeLabel(l, kind);
            const option = control(c, @tagName(kind), label, label, .{
                .fill = true,
                .selected = kind == value.purpose,
                .icon = if (kind == value.purpose) .check else null,
            });
            ids[index] = option.id;
            if (c.focus == option.id) focused = index;
            if (!option.clicked) continue;
            popup.dismiss();
            if (kind != value.purpose) {
                if (value.selected) {
                    action = .{ .purpose = .{ .index = menu.index, .purpose = kind } };
                } else self.records[menu.index].draft = kind;
            }
        }
        if (menu_open) {
            const keyboard = c.input.preedit == null and c.input.ime_commit == null;
            const current = focused orelse @as(usize, @backingInt(value.purpose));
            const next = if (keyboard and c.input.keyPressed(.down, .{}))
                (current + 1) % ids.len
            else if (keyboard and c.input.keyPressed(.up, .{}))
                (current + ids.len - 1) % ids.len
            else
                current;
            c.setFocus(ids[next]);
        }
        popup.end();
        if (!menu_open) self.menu = null;
        return action;
    }
};

const RowValue = struct {
    purpose: Purpose,
    selected: bool,
    manual: bool,
    matches: bool,

    fn in(self: RowValue, filter: ?Purpose) bool {
        return self.matches and (filter == null or filter.? == self.purpose);
    }
};

fn groupHeader(c: *ui.Context, l: Locale, group: []const u8, count: usize, folded: bool, searching: bool) bool {
    c.key(group);
    const header = ui.div(c).row().wFull().h(row_height).px(8).gap(5).itemsCenter().shrink(0).clip();
    defer header.end();
    const name = if (group.len == 0) t(l, "Other", "其他") else group;
    const hit = header.interact(.{
        .name = format(c, "{s} ({d})", .{ name, count }),
        .focusable = !searching,
        .cursor = if (searching) .arrow else .hand,
    });
    c.node(header.index).semantic = .{ .button = .{ .disabled = searching } };
    if (!searching and hit.hovered) _ = header.bg(c.theme.surface_hover);
    if (hit.focused and !searching) _ = header.border(c.theme.focus, c.theme.controls.focus_width);
    ui.icon(c, if (folded) .chevron_right else .chevron_down, null);
    const name_box = ui.div(c).row().shrink(1).minW(0).clip();
    ui.text(c, name, .{ .size = 13, .weight = .semibold, .truncate = true });
    name_box.end();
    ui.textf(c, .{ .size = 12, .color = c.theme.muted }, "{d}", .{count});
    return !searching and hit.clicked;
}

const ControlOptions = struct {
    icon: ?ui.Icon = null,
    width: ?f32 = null,
    fill: bool = false,
    outline: bool = false,
    selected: ?bool = null,
    disabled: bool = false,
};

/// Compact outlined and ghost controls keep text, state and icon in one hit target.
fn control(c: *ui.Context, key: []const u8, label: []const u8, name: []const u8, opts: ControlOptions) struct { id: ui.Id, clicked: bool } {
    c.key(key);
    const th = c.theme;
    const box = ui.div(c).row().h(control_height).itemsCenter().gap(3).px(6).shrink(0).rounded(th.radius).clip();
    defer box.end();
    if (opts.width) |width| _ = box.w(width);
    if (opts.fill) _ = box.wFull();
    const hit = box.interact(.{ .name = name, .focusable = !opts.disabled, .cursor = if (opts.disabled) .arrow else .hand });
    c.node(box.index).semantic = .{ .button = .{ .disabled = opts.disabled, .selected = opts.selected } };
    if (!opts.disabled and (hit.hovered or hit.pressed)) {
        _ = box.bg(if (hit.pressed) th.surface_pressed else th.surface_hover);
    } else if (opts.selected orelse false) _ = box.bg(th.tab_selected_background orelse th.surface_hover);
    if (!opts.disabled and hit.focused) {
        _ = box.border(th.focus, th.controls.focus_width);
    } else if (opts.outline) _ = box.border(if (opts.disabled) th.border else th.accent, th.controls.stroke);
    const ink = if (opts.disabled) th.muted else if (opts.outline) th.accent else th.text;
    if (opts.width != null or opts.fill) {
        const text_box = ui.div(c).w(0).grow(1).minW(0).clip();
        ui.text(c, label, .{ .size = 12, .truncate = true, .color = ink });
        text_box.end();
    } else ui.text(c, label, .{ .size = 12, .color = ink });
    if (opts.icon) |icon| ui.icon(c, icon, null);
    return .{ .id = hit.id, .clicked = hit.clicked and !opts.disabled };
}

fn matches(id: []const u8, query: []const u8) bool {
    if (query.len > id.len) return false;
    if (query.len == 0) return true;
    for (0..id.len - query.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(id[i..][0..query.len], query)) return true;
    }
    return false;
}

fn purposeLabel(l: Locale, purpose: Purpose) []const u8 {
    return switch (purpose) {
        .chat => t(l, "Chat", "聊天"),
        .image => t(l, "Image", "图片"),
        .video => t(l, "Video", "视频"),
        .tts => t(l, "TTS", "语音合成"),
        .stt => t(l, "STT", "语音识别"),
        .embedding => t(l, "Embedding", "向量"),
        .rerank => t(l, "Rerank", "重排"),
        .unknown => t(l, "Unknown", "未知"),
    };
}

fn t(l: Locale, en: []const u8, zh: []const u8) []const u8 {
    return if (l == .zh_cn) zh else en;
}

fn format(c: *ui.Context, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(c.alloc(), fmt, args) catch @panic("model picker label");
}

fn localizedFormat(c: *ui.Context, l: Locale, comptime en: []const u8, comptime zh: []const u8, args: anytype) []const u8 {
    return if (l == .zh_cn) format(c, zh, args) else format(c, en, args);
}

test "picker preserves candidate indices and scopes bulk independently of folding" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    state.open(&.{ "qwen-chat", "gpt-image-2", "gpt-chat" }, catalog.defaultPurpose, catalog.defaultGroup);
    const p: catalog.Provider = .{ .id = 4, .name = "Test" };
    try std.testing.expectEqual(@as(usize, 1), state.records[0].order);
    state.records[0].folded = true;
    state.records[2].draft = .embedding;
    state.filter = .embedding;
    try state.query.setText("  GPT  ");
    try std.testing.expect(state.shown(p, 2));
    try std.testing.expect(!state.shown(p, 1));
    const edit = state.editFor(p, 2);
    try std.testing.expectEqualStrings("gpt-chat", edit.id);
    try std.testing.expectEqual(Purpose.embedding, edit.purpose);

    var saved = p;
    saved.models = &.{.{ .id = "gpt-chat", .settings = .{ .purpose = .chat } }};
    try std.testing.expectEqual(Purpose.chat, state.editFor(saved, 2).purpose);
    try std.testing.expect(!state.shown(saved, 2));

    state.open(&.{"gpt-chat"}, catalog.defaultPurpose, catalog.defaultGroup);
    try std.testing.expectEqualStrings("", state.query.text());
    try std.testing.expect(state.filter == null);
    try std.testing.expect(state.records[0].draft == null and !state.records[0].folded);
}
