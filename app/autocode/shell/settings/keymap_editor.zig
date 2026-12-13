//! Searchable keymap workbench tab. The host owns configuration writes and reloads.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const contract = @import("autocode_settings_contract");
const Binding = contract.Binding;
const Shortcut = contract.Shortcut;
const Command = @import("../menus/menu_catalog.zig").Command;
const tr = @import("settings_content.zig").localized;
pub const Editor = struct {
    open: bool = false,
    editing: bool = false,
    query: ?ui.EditBuffer = null,
    draft: ?ui.EditBuffer = null,
    command: Command = .command_palette,
    context: usize = 0,
    filter: usize = 0,
    key_search: bool = false,
    exact: bool = false,
    search_keys: Shortcut = .{},
    edit_keys: Shortcut = .{},
    record: bool = false,
    original: ?usize = null,
    selected: ?usize = null,
    focus_row: bool = false,
    table_focus: ui.Id = 0,
    capture_focus: ui.Id = 0,
    saved_keys: [128]u8 = undefined,
    bindings_ptr: ?[*]const Binding = null,
    bindings_len: usize = 0,
    requested: ?contract.KeymapEdit = null,
    file_requested: bool = false,
    reload_requested: bool = false,
    status: enum { idle, saved, failed } = .idle,

    pub fn deinit(self: *Editor) void {
        if (self.query) |*value| value.deinit();
        if (self.draft) |*value| value.deinit();
        self.* = .{};
    }

    pub fn draw(self: *Editor, c: *ui.Context, locale: Locale, bindings: []const Binding, height: f32) void {
        if (self.query == null) self.query = buffer(c.gpa, 256);
        const snapshot_changed = self.bindings_ptr != bindings.ptr or self.bindings_len != bindings.len;
        if (snapshot_changed) {
            self.bindings_ptr = bindings.ptr;
            self.bindings_len = bindings.len;
            self.original = null;
            self.selected = null;
            self.editing = false;
        }
        const m = c.theme.controls;
        const h = @max(26, c.text.lineHeight(c.theme.textStyle(.{})) + 2 * m.button_pad_y);
        const page = ui.div(c).wFull().hFull().p(m.gap).gap(m.inset).clip();
        defer page.end();
        const width = (c.rectOf(page.id()) orelse ui.Rect{ .w = c.size.w }).w - 2 * m.gap;
        const stacked = width < 570;
        self.capture_focus = 0;
        var reset = snapshot_changed;
        {
            const toolbar = ui.div(c).wFull().h(if (stacked) 2 * h + m.inset else h).gap(m.inset).shrink(0);
            if (!stacked) _ = toolbar.row();
            defer toolbar.end();
            const search = ui.div(c).h(h);
            _ = if (stacked) search.wFull() else search.w(0).grow(1);
            const query = ui.textField(c, tr(locale, "Filter action names", "筛选动作名称"), &self.query.?, .{
                .key = "filter-actions",
                .placeholder = tr(locale, "Filter action names…", "筛选动作名称…"),
                .padding = m.inset,
            });
            search.end();
            reset = reset or query.changed;
            const compact = width < 430;
            const controls = ui.div(c).row().gap(m.inset).h(h).scrollX();
            _ = if (stacked) controls.wFull() else controls.w(430).shrink(0);
            defer controls.end();
            if (ui.button(c, tr(locale, "Keys", "按键"), .{ .selected = self.key_search, .height = h, .accessible_name = tr(locale, "Search by Keystrokes", "按快捷键搜索") }).clicked) {
                self.key_search = !self.key_search;
                self.search_keys = .{};
                reset = true;
            }
            const filters = [_][]const u8{
                tr(locale, "All Sources", "全部来源"),
                tr(locale, "User", "用户"),
                tr(locale, "Built-in", "内置"),
                tr(locale, "Conflicts", "冲突"),
            };
            const filter = ui.select(c, tr(locale, "Filter bindings", "筛选键位"), &filters, self.filter, .{ .width = if (compact) 96 else 116, .height = h, .compact = true, .menu_width = 144 });
            if (filter.picked) |index| {
                self.filter = index;
                reset = true;
            }
            const json_label = tr(locale, "Edit in JSON", "编辑 JSON");
            if (ui.button(c, if (compact) "JSON" else json_label, .{ .key = "edit-json", .accessible_name = json_label, .height = h }).clicked) self.file_requested = true;
            const create_label = tr(locale, "Create Keybinding", "创建键位绑定");
            if (ui.button(c, if (compact) tr(locale, "Create", "创建") else create_label, .{ .key = "create", .accessible_name = create_label, .height = h }).clicked) self.begin(c, null, null);
        }
        if (self.key_search) {
            const keys = ui.div(c).row().wFull().h(h).gap(m.inset).shrink(0);
            defer keys.end();
            if (capture(c, &self.search_keys, tr(locale, "Record keystrokes to filter", "录制用于筛选的快捷键"), h, &self.capture_focus)) reset = true;
            if (ui.button(c, tr(locale, "Exact", "精确匹配"), .{ .height = h, .selected = self.exact }).clicked) {
                self.exact = !self.exact;
                reset = true;
            }
            if (ui.button(c, tr(locale, "Clear", "清除"), .{ .height = h, .disabled = self.search_keys.len == 0 }).clicked) {
                self.search_keys = .{};
                reset = true;
            }
        }
        const headings = row(c, h, true, false);
        const slot = actionSlot(c, h);
        slot.end();
        const header = ui.div(c).w(0).grow(1).row().gap(m.gap).itemsCenter().clip();
        cells(c, .{ locale.text(.keymap_action), tr(locale, "Arguments", "参数"), locale.text(.keymap_keys), locale.text(.keymap_context), tr(locale, "Source", "来源") }, true);
        header.end();
        ui.div(c).w(m.gap).shrink(0).end();
        headings.end();

        const matches = self.filteredRows(c.alloc(), bindings);
        if (reset) self.selected = null;
        const extra_rows: f32 = @floatFromInt(@as(u8, @intFromBool(self.key_search)) + @as(u8, @intFromBool(stacked)));
        const show_footer = height >= (4 + extra_rows) * (h + m.inset) + 2 * m.gap or self.status != .idle;
        const chrome_rows = (if (show_footer) @as(f32, 3) else 2) + extra_rows;
        const list_h = @max(0, height - chrome_rows * (h + m.inset) - 2 * m.gap);
        const table = ui.div(c).wFull().h(list_h).shrink(0).clip();
        {
            defer table.end();
            const table_focused = c.focus != 0 and c.focus == self.table_focus;
            var reveal: ?ui.ListReveal = if (reset) .{ .index = 0, .alignment = .top } else null;
            if (table_focused and !self.editing and c.input.preedit == null and c.input.ime_commit == null and matches.len != 0) {
                const last = matches.len - 1;
                const current = @min(self.selected orelse 0, last);
                const next: ?usize = if (c.input.keyPressed(.home, .{})) 0 else if (c.input.keyPressed(.end, .{})) last else if (c.input.keyPressed(.up, .{})) current -| 1 else if (c.input.keyPressed(.down, .{})) if (self.selected == null) 0 else @min(last, current + 1) else null;
                if (next) |index| {
                    self.selected = index;
                    self.focus_row = true;
                    reveal = .{ .index = index };
                }
            }
            const list = ui.virtualListScroll(c, "keymap-bindings", matches.len, h, list_h, reveal);
            defer list.end();
            _ = list.area.viewport.interact(.{ .name = "keymap-bindings", .cursor = .arrow });
            if (matches.len == 0) {
                ui.text(c, tr(locale, "No matching keybindings", "没有匹配的键位绑定"), .{ .color = c.theme.muted });
            }
            for (matches[list.first..list.stop], list.first..) |index, ordinal| {
                const binding = bindings[index];
                const editable = editableCommand(binding);
                c.keyInt(index);
                const box = row(c, h, ordinal % 2 == 0, self.selected == ordinal);
                defer box.end();
                const hit = box.interact(.{ .name = binding.action.name, .cursor = if (editable != null) .hand else .arrow });
                c.node(box.index).semantic = .list_item;
                if (self.focus_row and self.selected == ordinal) {
                    self.focus_row = false;
                    c.setFocus(hit.id);
                }
                if (hit.focused) _ = box.border(c.theme.focus, m.stroke);
                if (hit.clicked) self.selected = ordinal;
                {
                    const action = actionSlot(c, h);
                    defer action.end();
                    if (editable != null) {
                        const edit = ui.button(c, "✎", .{ .accessible_name = tr(locale, "Edit keybinding", "编辑键位绑定"), .variant = .ghost, .pad_x = m.inset, .height = h });
                        if (edit.clicked or (hit.clicked and c.input.double_click) or (hit.focused and c.input.keyPressed(.enter, .{}))) {
                            self.selected = ordinal;
                            self.begin(c, index, binding);
                        }
                    }
                }
                const args = if (binding.action.input) |value| std.json.Stringify.valueAlloc(c.alloc(), value, .{}) catch unreachable else "";
                cells(c, .{ binding.action.name, args, binding.keystrokes, scope(locale, binding.context), source(locale, binding) }, false);
            }
            self.table_focus = if (c.focusWithin(table.id())) c.focus else 0;
        }
        if (!show_footer) return;
        const footer = ui.div(c).row().wFull().h(h).gap(m.inset).itemsCenter().shrink(0);
        defer footer.end();
        if (ui.button(c, tr(locale, "Reload keybindings", "重新加载快捷键"), .{ .variant = .ghost, .height = h, .truncate = true }).clicked) self.reload_requested = true;
        ui.text(c, switch (self.status) {
            .saved => tr(locale, "Keymap updated.", "键位映射已更新。"),
            .failed => tr(locale, "Keymap update failed; no changes applied.", "无法更新键位映射；未应用更改。"),
            .idle => tr(locale, "Only supported workbench bindings can be edited here.", "此处仅可编辑工作台支持的键位。"),
        }, .{ .truncate = true, .color = c.theme.muted });
    }

    fn filteredRows(self: *const Editor, arena: std.mem.Allocator, bindings: []const Binding) []const usize {
        var result: std.ArrayList(usize) = .empty;
        var counts: std.StringHashMapUnmanaged(usize) = .empty;
        if (self.filter == 3) for (bindings) |binding| {
            const keys = runtimeShortcut(binding) orelse continue;
            var buf: [128]u8 = undefined;
            const text = keys.format(&buf);
            const count = counts.getOrPut(arena, text) catch unreachable;
            if (!count.found_existing) {
                count.key_ptr.* = arena.dupe(u8, text) catch unreachable;
                count.value_ptr.* = 0;
            }
            count.value_ptr.* += 1;
        };
        const search = std.mem.trim(u8, self.query.?.text(), " \t\r\n");
        for (bindings, 0..) |binding, index| {
            if (self.filter == 1 and binding.source != .user or self.filter == 2 and binding.source == .user) continue;
            if (std.ascii.findIgnoreCase(binding.action.name, search) == null) continue;
            if (self.filter == 3) {
                const keys = runtimeShortcut(binding) orelse continue;
                var buf: [128]u8 = undefined;
                if ((counts.get(keys.format(&buf)) orelse 0) < 2) continue;
            }
            if (self.key_search and self.search_keys.len != 0) {
                const keys = Shortcut.parse(binding.keystrokes) orelse continue;
                if (self.exact and keys.len != self.search_keys.len) continue;
                if (!prefix(self.search_keys, keys)) continue;
            }
            result.append(arena, index) catch unreachable;
        }
        return result.items;
    }

    fn begin(self: *Editor, c: *ui.Context, index: ?usize, binding: ?Binding) void {
        if (self.draft == null) self.draft = buffer(c.gpa, 128);
        self.draft.?.setText(if (binding) |row_binding| row_binding.keystrokes else "") catch unreachable;
        self.original = index;
        self.context = if (binding) |row_binding| @intFromBool(row_binding.context.len != 0) else 0;
        self.command = if (binding) |row_binding| editableCommand(row_binding).? else .command_palette;
        self.edit_keys = .{};
        self.record = false;
        self.status = .idle;
        self.editing = true;
    }

    pub fn drawEditor(self: *Editor, c: *ui.Context, locale: Locale, bindings: []const Binding) void {
        const m = c.theme.controls;
        const h = @max(26, c.text.lineHeight(c.theme.textStyle(.{})) + 2 * m.button_pad_y);
        const dialog = ui.dialog(c, "keybinding-edit", &self.editing, .{ .w = 560, .h = 7 * h + 8 * m.gap }) orelse return;
        defer dialog.end();
        const old = if (self.original) |index| bindings[index] else null;
        const title = if (old == null) tr(locale, "Create Keybinding", "创建键位绑定") else tr(locale, "Edit Keybinding", "编辑键位绑定");
        dialog.setName(title);
        _ = dialog.panel.scrollY();
        ui.text(c, title, .{ .weight = .semibold });
        const actions = std.enums.values(Command);
        var labels: [actions.len][]const u8 = undefined;
        for (actions, &labels) |action, *label| label.* = std.fmt.allocPrint(c.alloc(), "{s} · {s}", .{ locale.text(action.label()), action.keymapAction() }) catch unreachable;
        const choice = ui.select(c, tr(locale, "Shortcut command", "快捷键命令"), &labels, @backingInt(self.command), .{ .width = @min(460, @max(0, c.size.w - 20)), .height = h });
        if (choice.picked) |index| self.command = actions[index];
        const scopes = [_][]const u8{ locale.text(.keymap_global), "Workspace" };
        if (old == null) {
            const context = ui.select(c, locale.text(.keymap_context), &scopes, self.context, .{ .width = 160, .height = h });
            if (context.picked) |index| self.context = index;
        } else ui.textf(c, .{ .color = c.theme.muted }, "{s}: {s}", .{ locale.text(.keymap_context), scopes[self.context] });
        const field = ui.textField(c, tr(locale, "Shortcut sequence", "快捷键序列"), &self.draft.?, .{
            .key = "sequence",
            .placeholder = tr(locale, "e.g. ctrl-alt-p or ctrl-k ctrl-s", "例如 ctrl-alt-p 或 ctrl-k ctrl-s"),
            .padding = m.inset,
        });
        if (c.focus == 0) c.setFocus(field.id);
        if (ui.button(c, tr(locale, "Record shortcut", "录制快捷键"), .{ .selected = self.record, .height = h }).clicked) {
            self.record = !self.record;
            self.edit_keys = .{};
        }
        if (self.record) {
            const recorder = ui.div(c).row().wFull().h(h).shrink(0);
            defer recorder.end();
            if (capture(c, &self.edit_keys, tr(locale, "Press keys here", "在此按下快捷键"), h, &self.capture_focus)) {
                var buf: [128]u8 = undefined;
                self.draft.?.setText(self.edit_keys.format(&buf)) catch unreachable;
            }
        }
        const context = if (self.context == 0) "" else "Workspace";
        const keys = Shortcut.parse(self.draft.?.text());
        const conflict = if (keys) |parsed| collision(bindings, parsed, context, self.original) else false;
        if (conflict) ui.text(c, tr(locale, "This shortcut is already used in this context.", "此快捷键已在该上下文中使用。"), .{ .color = c.theme.muted, .wrap = true });
        const controls = ui.div(c).row().wFull().gap(m.inset).scrollX();
        defer controls.end();
        const save = ui.button(c, tr(locale, "Save Keybinding", "保存键位绑定"), .{ .variant = .primary, .height = h, .disabled = keys == null or conflict });
        const remove = if (old != null) ui.button(c, tr(locale, "Unbind", "取消绑定"), .{ .height = h }).clicked else false;
        if (ui.button(c, locale.text(.cancel), .{ .height = h }).clicked) dialog.dismiss();
        if (save.clicked or remove) {
            // Use the original spelling for in-place edits; the merge key is textual.
            const same = if (old) |b| if (keys) |parsed| equal(parsed, Shortcut.parse(b.keystrokes).?) else false else false;
            const spelling = if (remove or same) old.?.keystrokes else keys.?.format(&self.saved_keys);
            self.requested = .{
                .keys = spelling,
                .action = if (remove) null else self.command.keymapAction(),
                .context = context,
                .use_key_equivalents = if (old) |b| b.use_key_equivalents else false,
                .previous_keys = if (!remove and !same and old != null) old.?.keystrokes else null,
            };
            dialog.dismiss();
        }
    }
};

fn buffer(gpa: std.mem.Allocator, limit: usize) ui.EditBuffer {
    var value: ui.EditBuffer = .init(gpa);
    value.max_bytes = limit;
    value.reject_nul = true;
    return value;
}

fn scope(locale: Locale, context: []const u8) []const u8 {
    return if (context.len == 0) locale.text(.keymap_global) else context;
}

fn source(locale: Locale, binding: Binding) []const u8 {
    return switch (binding.source) {
        .default => tr(locale, "Default", "默认"),
        .base => tr(locale, "Base", "基础方案"),
        .user => tr(locale, "User", "用户"),
    };
}

fn row(c: *ui.Context, height: f32, tinted: bool, selected: bool) ui.Div {
    const m = c.theme.controls;
    const box = ui.div(c).row().wFull().h(height).shrink(0).px(m.inset).gap(m.gap).itemsCenter().clip();
    if (selected) _ = box.bg(c.theme.surface_pressed) else if (tinted) _ = box.bg(c.theme.surface);
    return box;
}

fn actionSlot(c: *ui.Context, height: f32) ui.Div {
    return ui.div(c).w(height).h(height).shrink(0).center();
}

fn cells(c: *ui.Context, columns: [5][]const u8, header: bool) void {
    for (columns, [_]f32{ 2.7, 1, 1.5, 1, 0.75 }, 0..) |text, width, index| {
        const cell = ui.div(c).w(0).grow(width).clip();
        defer cell.end();
        ui.text(c, text, .{ .weight = if (header) .semibold else .regular, .truncate = true, .mono = !header and index == 2, .color = if (!header and index > 2) c.theme.muted else c.theme.text });
    }
}

fn capture(c: *ui.Context, keys: *Shortcut, hint: []const u8, height: f32, focus: *ui.Id) bool {
    c.key(hint);
    const m = c.theme.controls;
    const box = ui.div(c).row().w(0).grow(1).h(height).px(m.inset).itemsCenter().rounded(c.theme.radius).bg(c.theme.background).clip();
    defer box.end();
    const hit = box.interact(.{ .name = hint });
    _ = box.border(if (hit.focused) c.theme.focus else c.theme.border, m.stroke);
    c.node(box.index).semantic = .{ .button = .{} };
    if (hit.focused) focus.* = hit.id;
    var changed = false;
    if (hit.focused and c.input.preedit == null and c.input.ime_commit == null) {
        for (c.input.keys()) |event| {
            if (event.mods.super or event.mods.alt_gr or (event.key == .character and (event.character == 0 or event.character > 127))) continue;
            if (event.key == .backspace and event.mods == (ui.input.Mods{})) {
                keys.len -|= 1;
                changed = true;
                continue;
            }
            var buf: [128]u8 = undefined;
            var single: Shortcut = .{ .len = 1 };
            single.strokes[0] = event;
            const valid = Shortcut.parse(single.format(&buf)) orelse continue;
            if (keys.len == keys.strokes.len) keys.len = 0;
            keys.strokes[keys.len] = valid.strokes[0];
            keys.len += 1;
            changed = true;
        }
    }
    const text = if (keys.len == 0) hint else keys.format(c.alloc().create([128]u8) catch unreachable);
    ui.text(c, text, .{ .truncate = true, .color = if (keys.len == 0) c.theme.muted else c.theme.text });
    if (changed) c.changed = true;
    return changed;
}

fn runtimeShortcut(binding: Binding) ?Shortcut {
    if (binding.context.len != 0 and !std.mem.eql(u8, binding.context, "Workspace")) return null;
    return Shortcut.parse(binding.keystrokes);
}

fn editableCommand(binding: Binding) ?Command {
    if (runtimeShortcut(binding) == null or binding.action.input != null) return null;
    return Command.fromKeymapAction(binding.action.name);
}

fn prefix(a: Shortcut, b: Shortcut) bool {
    if (a.len > b.len) return false;
    for (a.strokes[0..a.len], b.strokes[0..a.len]) |x, y| if (!Shortcut.matches(x, y)) return false;
    return true;
}

fn equal(a: Shortcut, b: Shortcut) bool {
    return a.len == b.len and prefix(a, b);
}

fn collision(bindings: []const Binding, keys: Shortcut, context: []const u8, original: ?usize) bool {
    const unchanged = if (original) |i| equal(keys, Shortcut.parse(bindings[i].keystrokes).?) else false;
    if (unchanged) return false;
    for (bindings, 0..) |binding, index| {
        if (index == original or !std.mem.eql(u8, binding.context, context)) continue;
        if (Shortcut.parse(binding.keystrokes)) |existing| if (equal(keys, existing)) return true;
    }
    return false;
}
