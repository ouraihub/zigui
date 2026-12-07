//! Background log preferences and a structured, read-only viewer.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const General = @import("autocode_settings_contract").General;
const tr = @import("settings_content.zig").localized;
const data = @import("log_viewer_data.zig");

pub const State = struct {
    pub const Snapshot = data.Snapshot;
    pub const Row = data.Row;
    pub const Source = struct {
        io: std.Io,
        folder: ?std.Io.Dir,
        memory: *anyopaque,
        recent: *const fn (*anyopaque, std.mem.Allocator) std.mem.Allocator.Error![]const Row,
        local_seconds: *const fn (i64) ?u32,
    };

    visible: bool = false,
    level: General.LogLevel = .info,
    level_pinned: bool = false,
    requested: ?General.Change = null,
    source: ?Source = null,
    snapshot: ?Snapshot = null,
    query: ?ui.EditBuffer = null,
    trace: ?data.Trace = null,
    category: ?data.Category = null,
    layer: ?Layer = null,
    issues: bool = false,
    selected: ?u64 = null,
    row_focus: ?struct { id: ui.Id, position: usize } = null,
    last_first: usize = 0,
    last_anchor: ?u64 = null,
    reanchor: bool = false,
    refresh_requested: bool = false,
    open_requested: bool = false,
    reveal: bool = false,
    notice: enum { none, refresh_failed, folder_failed, save_failed, copied, trace_id_copied, copy_failed } = .none,

    pub fn deinit(self: *State) void {
        if (self.snapshot) |*snapshot| snapshot.deinit();
        if (self.query) |*query| query.deinit();
    }

    pub fn refresh(self: *State, a: std.mem.Allocator) void {
        self.refresh_requested = false;
        if (!self.visible) return;
        const source = self.source orelse return;
        var snapshot: Snapshot = .init(a);
        if (load(source, &snapshot)) {
            if (self.snapshot) |*old| old.deinit();
            self.snapshot = snapshot;
            self.reanchor = true;
            if (self.notice == .refresh_failed) self.notice = .none;
        } else |_| {
            snapshot.deinit();
            self.notice = .refresh_failed;
        }
    }

    fn load(source: Source, snapshot: *Snapshot) std.mem.Allocator.Error!void {
        if (source.folder) |dir| try snapshot.readDisk(source.io, dir);
        try snapshot.mergeMemory(try source.recent(source.memory, snapshot.arena.allocator()));
    }

    pub fn draw(self: *State, c: *ui.Context, l: Locale, page: ui.Div, height: f32, width: f32) ?ui.Id {
        const m = c.theme.controls;
        const pad = 2 * m.gap;
        _ = page.p(pad).scrollY();
        const content_w = @max(0, width - 2 * pad);
        const preference_focus = self.drawPreferences(c, l, content_w);
        if (!self.visible) {
            self.drawNotice(c, l);
            return preference_focus;
        }
        if (self.query == null) self.query = .init(c.gpa);
        const card_pad = @max(8, m.gap);
        const card = ui.div(c).wFull().shrink(0).p(card_pad).gap(m.gap)
            .rounded(c.theme.radius).border(c.theme.border, m.stroke);
        defer card.end();
        const inner = @max(0, content_w - 2 * card_pad);
        const rows = if (self.snapshot) |s| s.rows.items else &.{};
        const header = self.drawHeader(c, l, inner, rows.len);
        const toolbar = self.drawFilters(c, l, inner, rows);
        const reset = self.reveal or header.changed or toolbar.changed;
        self.reveal = false;
        const filter: data.Filter = .{
            .query = std.mem.trim(u8, self.query.?.text(), " \t\r\n"),
            .trace = self.trace,
            .trace_short = true,
            .issues = self.issues,
            .category = self.category,
            .layer = if (self.layer) |*name| name.slice() else null,
        };
        var visible_rows: [2 * data.record_limit]usize = undefined;
        var count: usize = 0;
        for (rows, 0..) |row, i| if (filter.matches(row)) {
            visible_rows[count] = i;
            count += 1;
        };
        const matching = visible_rows[0..count];
        if (self.trace) |id| {
            var hex: [16]u8 = undefined;
            const clear = c.alloc().print("{s} {s} ×", .{ tr(l, "Clear trace", "清除调用链筛选"), traceHex(&hex, id)[0..8] }) catch "";
            const bar = ui.div(c).wFull().itemsStart().shrink(0);
            if (ui.button(c, clear, .{ .key = "log-clear-trace", .variant = .ghost, .pad_x = 4 }).clicked) {
                self.trace = null;
                self.reveal = true;
                c.changed = true;
            }
            bar.end();
        }
        if (header.copy) self.copyMatching(c, rows, matching);
        self.drawNotice(c, l);
        if (self.snapshot) |s| if (s.partial) ui.text(c, tr(l, "Some log files could not be read.", "部分日志文件无法读取。"), .{ .color = c.theme.muted, .wrap = true });
        if (count == 0) {
            self.row_focus = null;
            const empty = if (self.snapshot == null and self.source != null and self.notice != .refresh_failed)
                tr(l, "Loading logs…", "正在加载日志…")
            else if (rows.len == 0)
                tr(l, "No logs yet.", "还没有日志。")
            else if (self.issues and filter.query.len == 0 and self.category == null and self.layer == null and self.trace == null)
                tr(l, "No warnings or errors.", "没有警告或错误。")
            else
                tr(l, "No matching logs.", "没有符合筛选的日志。");
            ui.text(c, empty, .{ .color = c.theme.muted, .wrap = true });
        } else {
            const line = c.text.lineHeight(c.theme.textStyle(.{ .mono = true, .size = rowFont(c) }));
            const expanded = inner >= c.theme.font_size * 35;
            const row_h = if (expanded) @max(19, line + 3) else @max(34, 2 * line + 5);
            const reserved = (if (header.stacked) @as(f32, 16) else 12) * c.theme.font_size;
            const list_h = @min(@min(520, @as(f32, @floatFromInt(count)) * row_h), @max(4 * row_h, height - reserved));
            self.drawRows(c, l, rows, matching, row_h, list_h, inner, expanded, reset);
        }
        return toolbar.focus orelse preference_focus;
    }

    fn drawPreferences(self: *State, c: *ui.Context, l: Locale, width: f32) ?ui.Id {
        const m = c.theme.controls;
        const stacked = width < c.theme.font_size * 20;
        const title = tr(l, "Show background logs", "显示后台日志");
        var visible = self.visible;
        const display = preferenceRow(c, stacked);
        preferenceText(c, if (stacked) width else width - 2 * m.toggle_height - m.gap, title, tr(l, "Logs are read only while this page is open. Background writing continues.", "日志只在此页打开时读取，不影响后台写入。"));
        if (ui.toggleStyled(c, title, &visible, .{ .key = "logs-visible", .show_label = false }).clicked) self.requested = .{ .log_visible = visible };
        const focus = c.preferredFocusWithin(display.id());
        display.end();
        ui.divider(c);
        const select_width = @min(width, @max(100, c.theme.font_size * 7));
        const level_label = tr(l, "Log level", "日志级别");
        const level = preferenceRow(c, stacked);
        preferenceText(c, if (stacked) width else width - select_width - m.gap, level_label, if (self.level_pinned)
            tr(l, "Controlled by AUTOCODE_LOG.", "已由环境变量 AUTOCODE_LOG 指定，此处设置不生效。")
        else
            tr(l, "Use Debug for troubleshooting. Changes apply immediately.", "排查问题时打开调试级别，立即生效。"));
        if (!stacked) ui.spacer(c);
        const levels = std.enums.values(General.LogLevel);
        var labels: [levels.len][]const u8 = undefined;
        for (levels, &labels) |value, *label| label.* = switch (value) {
            .debug => tr(l, "Debug", "调试"),
            .info => tr(l, "Info", "信息"),
            .warn => tr(l, "Warning", "警告"),
            .err => tr(l, "Error", "错误"),
        };
        const picked = ui.select(c, level_label, &labels, @backingInt(self.level), .{
            .key = "log-level",
            .width = select_width,
            .disabled = self.level_pinned or self.source == null,
        });
        if (picked.picked) |index| {
            const value = levels[index];
            if (value != self.level) self.requested = .{ .log_level = value };
        }
        level.end();
        ui.divider(c);
        return focus;
    }

    const Header = struct { changed: bool, copy: bool, stacked: bool };
    fn drawHeader(self: *State, c: *ui.Context, l: Locale, width: f32, count: usize) Header {
        const m = c.theme.controls;
        const issue = tr(l, "Issues only", "只看问题");
        const refresh_label = tr(l, "Refresh", "刷新");
        const copy_label = tr(l, "Copy current logs", "复制当前日志");
        const folder_label = tr(l, "Open log folder", "打开日志目录");
        const pad_x = @max(5, m.inset);
        const actions_w = textWidth(c, refresh_label) + textWidth(c, copy_label) + textWidth(c, folder_label) + 6 * pad_x + 2 * m.gap;
        const issue_w = textWidth(c, issue) + 2 * m.toggle_height + m.gap;
        const stacked = width < c.theme.font_size * 11 + actions_w + issue_w + 2 * m.gap + 4;
        const header = ui.div(c).wFull().gap(m.gap).shrink(0);
        defer header.end();
        if (!stacked) _ = header.row().itemsCenter();
        const heading = ui.div(c).gap(2);
        _ = heading.w(if (stacked) width else @max(0, width - actions_w - issue_w - 2 * m.gap - 4));
        ui.text(c, tr(l, "Background logs", "后台日志"), .{ .size = c.theme.font_size * 1.14, .weight = .semibold });
        ui.textf(c, .{ .size = rowFont(c), .color = c.theme.muted, .wrap = true }, "{s}{d}{s}", .{
            tr(l, "Recent ", "最近 "),
            count,
            tr(l, " records · Local time · refreshes every 2 s", " 条 · 本地时间 · 每 2 秒刷新"),
        });
        heading.end();
        const controls = ui.div(c).gap(m.gap).shrink(0).itemsStart();
        defer controls.end();
        if (width >= actions_w + issue_w + m.gap) _ = controls.row().w(actions_w + issue_w + m.gap + 4).itemsCenter();
        const changed = ui.toggleStyled(c, issue, &self.issues, .{ .key = "logs-issues" }).clicked;
        const actions = ui.div(c).gap(m.gap).itemsStart();
        defer actions.end();
        if (width >= actions_w) _ = actions.row().w(actions_w + 2).itemsCenter();
        if (ui.button(c, refresh_label, .{ .key = "log-refresh", .pad_x = pad_x, .disabled = self.source == null }).clicked) self.refresh_requested = true;
        const copy = ui.button(c, copy_label, .{ .key = "log-copy", .pad_x = pad_x, .disabled = count == 0 or c.clipboard == null }).clicked;
        if (ui.button(c, folder_label, .{ .key = "log-open", .pad_x = pad_x, .disabled = self.source == null or self.source.?.folder == null }).clicked) self.open_requested = true;
        return .{ .changed = changed, .copy = copy, .stacked = stacked };
    }

    const Toolbar = struct { changed: bool, focus: ?ui.Id };
    fn drawFilters(self: *State, c: *ui.Context, l: Locale, width: f32, rows: []const data.Row) Toolbar {
        const gap = c.theme.controls.gap;
        const menu_w = @max(96, @min(140, c.theme.font_size * 8));
        const inline_search = width >= 2 * menu_w + 2 * gap + c.theme.font_size * 12;
        const tools = ui.div(c).wFull().gap(gap).shrink(0);
        defer tools.end();
        if (inline_search) _ = tools.row().itemsCenter();
        const menus = ui.div(c).gap(gap).shrink(0).itemsStart();
        if (width >= 2 * menu_w + gap) _ = menus.row().itemsCenter();
        const categories = std.meta.tags(data.Category);
        var labels: [categories.len + 1][]const u8 = undefined;
        labels[0] = tr(l, "All events", "全部事件");
        for (categories, labels[1..]) |cat, *label| label.* = categoryLabel(l, cat);
        var changed = false;
        const event_pick = ui.select(c, tr(l, "Filter by event", "按事件筛选"), &labels, if (self.category) |cat| @as(usize, @backingInt(cat)) + 1 else 0, .{ .key = "log-events", .width = @min(width, menu_w), .compact = true });
        if (event_pick.picked) |i| {
            self.category = if (i == 0) null else categories[i - 1];
            changed = true;
        }
        var layers: [32][]const u8 = undefined;
        var n: usize = 1;
        layers[0] = tr(l, "All layers", "全部层级");
        if (self.layer) |*selected| {
            layers[n] = selected.slice();
            n += 1;
        }
        for (rows) |row| {
            const layer = row.layer;
            if (layer.len == 0 or layer.len > Layer.max or n == layers.len) continue;
            for (layers[1..n]) |prior| {
                if (std.mem.eql(u8, layer, prior)) break;
            } else {
                layers[n] = layer;
                n += 1;
            }
        }
        const stable = c.alloc().alloc([]const u8, n) catch return .{ .changed = changed, .focus = null };
        stable[0] = layers[0];
        for (layers[1..n], stable[1..]) |name, *out| out.* = own(c, name);
        const layer_pick = ui.select(c, tr(l, "Filter by layer", "按层级筛选"), stable, if (self.layer == null) 0 else 1, .{ .key = "log-layers", .width = @min(width, menu_w), .compact = true });
        if (layer_pick.picked) |i| {
            self.layer = if (i == 0) null else Layer.init(stable[i]);
            changed = true;
        }
        menus.end();
        const field = ui.div(c);
        defer field.end();
        _ = if (inline_search) field.w(0).grow(1) else field.wFull();
        const name = tr(l, "Search logs", "搜索日志");
        const hint = tr(l, "Filter: Trace ID, operation, module", "筛选：Trace ID、操作、模块名");
        changed = ui.textField(c, name, &self.query.?, .{ .key = "log-query", .placeholder = hint }).changed or changed;
        return .{ .changed = changed, .focus = c.preferredFocusWithin(field.id()) };
    }

    fn copyMatching(self: *State, c: *ui.Context, rows: []const data.Row, matching: []const usize) void {
        if (matching.len == 0) return;
        const clipboard = c.clipboard orelse return;
        var output: std.ArrayList(u8) = .empty;
        for (matching) |index| {
            output.appendSlice(c.alloc(), rows[index].raw) catch {
                self.notice = .copy_failed;
                return;
            };
            output.append(c.alloc(), '\n') catch {
                self.notice = .copy_failed;
                return;
            };
        }
        self.notice = if (clipboard.write(output.items)) .copied else .copy_failed;
    }

    fn drawNotice(self: *const State, c: *ui.Context, l: Locale) void {
        const label = switch (self.notice) {
            .none => return,
            .refresh_failed => tr(l, "Could not refresh logs.", "无法刷新日志。"),
            .folder_failed => tr(l, "Could not open the log folder.", "无法打开日志目录。"),
            .save_failed => tr(l, "Could not save log preferences.", "无法保存日志设置。"),
            .copied => tr(l, "Copied the currently filtered logs.", "已复制当前显示的日志。"),
            .trace_id_copied => tr(l, "Trace ID copied.", "已复制诊断 ID。"),
            .copy_failed => tr(l, "Could not copy logs to the clipboard.", "无法将日志复制到剪贴板。"),
        };
        ui.text(c, label, .{ .color = c.theme.muted, .size = rowFont(c), .wrap = true });
    }

    fn drawRows(self: *State, c: *ui.Context, l: Locale, rows: []const data.Row, matching: []const usize, row_h: f32, height: f32, width: f32, expanded: bool, reset: bool) void {
        var reveal: ?ui.ListReveal = if (reset) .{ .index = 0, .alignment = .top } else null;
        var navigate: ?usize = null;
        if (!reset and !self.reanchor and c.input.preedit == null and c.input.ime_commit == null) if (self.row_focus) |row| {
            if (row.id == c.focus and row.position < matching.len) {
                const at = row.position;
                navigate = if (c.input.keyPressed(.up, .{})) at -| 1 else if (c.input.keyPressed(.down, .{})) @min(at + 1, matching.len - 1) else if (c.input.keyPressed(.home, .{})) 0 else if (c.input.keyPressed(.end, .{})) matching.len - 1 else null;
                if (navigate) |i| reveal = .{ .index = i };
            }
        };
        if (!reset and self.reanchor and self.last_first > 0) if (self.last_anchor) |anchor| {
            for (matching, 0..) |index, pos| if (rowKey(rows[index]) == anchor) {
                if (pos != self.last_first) reveal = .{ .index = pos, .alignment = .top };
                break;
            };
        };
        self.reanchor = false;
        const list = ui.virtualListScroll(c, tr(l, "Recent log records", "最近的日志记录"), matching.len, row_h, height, reveal);
        defer list.end();
        self.last_first = list.first;
        self.last_anchor = if (list.first < matching.len) rowKey(rows[matching[list.first]]) else null;
        self.row_focus = null;
        for (list.first..list.stop) |pos| {
            const row = rows[matching[pos]];
            var key = rowKey(row);
            for (matching[list.first..pos]) |prior| {
                if (std.mem.eql(u8, rows[prior].raw, row.raw)) key = std.hash.Wyhash.hash(key, std.mem.asBytes(&pos));
            }
            self.drawRow(c, l, row, key, pos, row_h, width, expanded, navigate == pos);
        }
    }

    fn drawRow(self: *State, c: *ui.Context, l: Locale, row: data.Row, key: u64, position: usize, height: f32, width: f32, expanded: bool, focus: bool) void {
        const gap = @max(4, c.theme.controls.inset);
        c.keyInt(key);
        const box = ui.div(c).wFull().h(height).shrink(0).gap(2).justifyCenter().px(gap).clip().rounded(c.theme.radius);
        defer box.end();
        const event = if (row.malformed()) tr(l, "Unparsed log line", "未解析的日志行") else own(c, row.event);
        const hit = box.interact(.{ .name = event });
        if (hit.clicked or focus) self.selected = key;
        if (focus) c.setFocus(box.id());
        if (c.focus == box.id()) {
            self.row_focus = .{ .id = box.id(), .position = position };
            _ = box.border(c.theme.focus, c.theme.controls.focus_width);
        }
        const selected = self.selected == key;
        c.node(box.index).semantic = .{ .button = .{ .selected = selected } };
        if (selected or hit.hovered) _ = box.bg(if (selected) c.theme.surface_pressed else c.theme.surface_hover);
        if (expanded) _ = box.row().gap(2 * gap).itemsCenter();
        const meta = ui.div(c).row().gap(gap).itemsCenter().shrink(0);
        var time: [8]u8 = undefined;
        const seconds = if (row.ts) |ts| if (self.source) |source| source.local_seconds(ts) else null else null;
        const time_text = if (seconds) |value| own(c, logTime(&time, value)) else "—";
        column(c, time_text, "00:00:00", c.theme.muted);
        const level = if (row.level) |value| switch (value) {
            .debug => "DEBUG",
            .info => "INFO",
            .warn => "WARN",
            .err => "ERROR",
        } else "—";
        column(c, level, "ERROR", levelColor(c, row));
        if (row.trace) |id| {
            var hex: [16]u8 = undefined;
            const short = traceHex(&hex, id)[0..8];
            const trace_name = c.alloc().print("{s} {s} · {s}", .{ tr(l, "Filter trace", "筛选调用链"), short, event }) catch "";
            if (inlineLink(c, "trace", own(c, short), trace_name, self.trace == id)) {
                self.trace = if (self.trace == id) null else id;
                self.reveal = true;
                c.changed = true;
            }
            if (row.category() == .start and c.clipboard != null and inlineLink(c, "copy-id", tr(l, "Copy", "复制"), tr(l, "Copy diagnostic ID", "复制诊断 ID"), false)) {
                self.notice = if (c.clipboard.?.write(traceHex(&hex, id))) .trace_id_copied else .copy_failed;
                c.changed = true;
            }
        }
        meta.end();
        const layer = if (expanded and !row.malformed()) own(c, row.layer) else "";
        const detail = if (row.category() != .other or row.code != null or row.elapsed_ms != null) summary(c, l, row) else "";
        const mono = c.theme.textStyle(.{ .mono = true, .size = rowFont(c) });
        const meta_width = c.text.width("00:00:00ERROR", mono) + gap + 2 + if (row.trace != null)
            c.text.width("00000000", mono) + gap + 4 + (if (row.category() == .start and c.clipboard != null) c.text.width(tr(l, "Copy", "复制"), mono) + gap + 4 else 0)
        else
            0;
        // Match the row's padding and reserve the virtual scrollbar's gutter.
        const available = @max(0, width - 2 * gap - c.theme.controls.gap - (if (expanded) meta_width + 2 * gap else 0));
        const trailing = (if (layer.len == 0) 0 else c.text.width(layer, mono) + 2 * gap) + (if (detail.len == 0) 0 else c.text.width(detail, mono) + 2 * gap);
        const rest = ui.div(c).row().gap(2 * gap).itemsCenter().w(available);
        defer rest.end();
        const operation = ui.div(c).w(@min(c.text.width(event, mono), @max(0, available - trailing))).clip();
        ui.text(c, event, .{ .mono = true, .size = rowFont(c), .color = if (row.malformed()) c.theme.muted else c.theme.accent, .truncate = true });
        operation.end();
        if ((hit.hovered or hit.focused) and !row.malformed()) ui.tooltip(c, box.id(), event);
        if (layer.len != 0) ui.text(c, layer, .{ .mono = true, .size = rowFont(c), .color = c.theme.muted });
        if (detail.len != 0) ui.text(c, detail, .{ .mono = true, .size = rowFont(c), .color = levelColor(c, row) });
    }
};

const Layer = struct {
    const max = 40;
    bytes: [max]u8 = undefined,
    len: usize,

    fn init(name: []const u8) Layer {
        var value: Layer = .{ .len = name.len };
        @memcpy(value.bytes[0..name.len], name);
        return value;
    }

    fn slice(self: *const Layer) []const u8 {
        return self.bytes[0..self.len];
    }
};

fn preferenceRow(c: *ui.Context, stacked: bool) ui.Div {
    const row = ui.div(c).wFull().shrink(0).gap(c.theme.controls.gap).py(c.theme.controls.gap);
    return if (stacked) row.itemsStart() else row.row().itemsCenter();
}

fn preferenceText(c: *ui.Context, width: f32, title: []const u8, hint: []const u8) void {
    const text = ui.div(c).gap(2);
    defer text.end();
    _ = text.w(@max(0, width));
    ui.text(c, title, .{ .weight = .semibold, .wrap = true });
    ui.text(c, hint, .{ .size = rowFont(c), .color = c.theme.muted, .wrap = true });
}

fn own(c: *ui.Context, text: []const u8) []const u8 {
    // Paint and accessibility nodes outlive host-side snapshot replacement.
    return c.alloc().dupe(u8, text) catch "";
}

fn rowKey(row: data.Row) u64 {
    return std.hash.Wyhash.hash(0, row.raw);
}

fn rowFont(c: *const ui.Context) f32 {
    return @max(11, c.theme.font_size * 0.83);
}

fn textWidth(c: *ui.Context, text: []const u8) f32 {
    return c.text.width(text, c.theme.textStyle(.{}));
}

fn column(c: *ui.Context, text: []const u8, sample: []const u8, color: ui.Color) void {
    const size = rowFont(c);
    const box = ui.div(c).w(c.text.width(sample, c.theme.textStyle(.{ .mono = true, .size = size })) + 1).shrink(0);
    defer box.end();
    ui.text(c, text, .{ .mono = true, .size = size, .color = color });
}

fn inlineLink(c: *ui.Context, key: []const u8, label: []const u8, name: []const u8, selected: bool) bool {
    c.key(key);
    const box = ui.div(c).shrink(0).px(2).rounded(3);
    defer box.end();
    const hit = box.interact(.{ .name = name, .cursor = .hand });
    c.node(box.index).semantic = .{ .button = .{ .selected = selected } };
    if (hit.focused) _ = box.border(c.theme.focus, c.theme.controls.focus_width);
    if (hit.hovered or selected) _ = box.bg(c.theme.surface_hover);
    ui.text(c, label, .{ .mono = true, .size = rowFont(c), .color = c.theme.accent });
    return hit.clicked;
}

fn traceHex(buf: *[16]u8, id: data.Trace) []const u8 {
    return std.fmt.bufPrint(buf, "{x:0>16}", .{id}) catch unreachable;
}

fn logTime(buf: *[8]u8, seconds: u32) []const u8 {
    const parts = [_]u32{ seconds / 3600, seconds / 60 % 60, seconds % 60 };
    buf.* = "00:00:00".*;
    for (parts, [_]usize{ 0, 3, 6 }) |part, offset| {
        buf[offset] = '0' + @as(u8, @intCast(part / 10));
        buf[offset + 1] = '0' + @as(u8, @intCast(part % 10));
    }
    return buf;
}

fn levelColor(c: *const ui.Context, row: data.Row) ui.Color {
    const dark = c.theme.text.r > c.theme.background.r;
    return if (row.level) |level| switch (level) {
        .err => if (dark) .hex(0xff9393) else .hex(0xb32e36),
        .warn => if (dark) .hex(0xf0c674) else .hex(0x875400),
        .debug => c.theme.muted,
        .info => c.theme.text,
    } else c.theme.muted;
}

fn categoryLabel(l: Locale, category: data.Category) []const u8 {
    return switch (category) {
        .start => tr(l, "Started", "开始"),
        .end => tr(l, "Completed", "完成"),
        .@"error" => tr(l, "Failed", "失败"),
        .cancel => tr(l, "Canceled", "取消"),
        .timeout => tr(l, "Timed out", "超时"),
        .other => tr(l, "Other", "其他"),
    };
}

fn summary(c: *ui.Context, l: Locale, row: data.Row) []const u8 {
    const title = categoryLabel(l, row.category());
    const code = if (row.code) |value| c.alloc().print("{f}", .{value}) catch "" else "";
    return if (row.elapsed_ms) |ms|
        c.alloc().print("{s} {d} ms{s}{s}", .{ title, ms, if (code.len == 0) "" else " · ", code }) catch title
    else if (code.len != 0)
        c.alloc().print("{s} · {s}", .{ title, code }) catch title
    else
        title;
}
