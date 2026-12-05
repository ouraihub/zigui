//! Settings log viewer built from the standard text field, checkbox and dock list controls.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const tr = @import("settings_content.zig").localized;
const data = @import("log_viewer_data.zig");

pub const State = struct {
    pub const Snapshot = data.Snapshot;
    pub const Source = struct {
        io: std.Io,
        folder: ?std.Io.Dir,
        memory: *anyopaque,
        // Returned lines and the array must be owned by the snapshot's arena.
        recent: *const fn (*anyopaque, std.mem.Allocator) std.mem.Allocator.Error![]const []const u8,
    };

    source: ?Source = null,
    snapshot: ?Snapshot = null,
    query: ?ui.EditBuffer = null,
    trace: ?ui.EditBuffer = null,
    issues: bool = false,
    selected: ?usize = null,
    row_focus: ?struct { id: ui.Id, position: usize } = null,
    refresh_requested: bool = false,
    open_requested: bool = false,
    reveal: bool = false,
    notice: enum { none, refresh_failed, folder_failed, line_copied, trace_id_copied, trace_copied, copy_failed } = .none,

    pub fn deinit(self: *State) void {
        if (self.snapshot) |*snapshot| snapshot.deinit();
        if (self.query) |*query| query.deinit();
        if (self.trace) |*trace| trace.deinit();
    }

    pub fn refresh(self: *State, a: std.mem.Allocator) void {
        self.refresh_requested = false;
        self.notice = .none;
        const source = self.source orelse return;
        var snapshot: Snapshot = .init(a);
        if (load(source, &snapshot)) {
            if (self.snapshot) |*old| old.deinit();
            self.snapshot = snapshot;
            self.selected = null;
            self.row_focus = null;
            self.reveal = true;
        } else |_| {
            snapshot.deinit();
            self.notice = .refresh_failed;
        }
    }

    fn load(source: Source, snapshot: *Snapshot) std.mem.Allocator.Error!void {
        if (source.folder) |dir| try snapshot.readDisk(source.io, dir);
        try snapshot.mergeMemory(try source.recent(source.memory, snapshot.arena.allocator()));
    }

    pub fn draw(self: *State, c: *ui.Context, locale: Locale, page: ui.Div, height: f32, width: f32) ?ui.Id {
        const m = c.theme.controls;
        const gap = m.gap;
        const line = c.text.lineHeight(.{ .size = c.theme.font_size });
        const control_h = line + 2 * m.button_pad_y;
        _ = page.p(2 * gap).scrollY();

        ui.text(c, tr(locale, "Recent logs", "最近的日志"), .{ .size = c.theme.font_size * 1.25, .weight = .semibold });
        if (self.query == null) self.query = .init(c.gpa);
        if (self.trace == null) self.trace = .init(c.gpa);
        const wide = width >= 42 * c.theme.font_size;
        const pending_reveal = self.reveal;
        self.reveal = false;
        var edited: bool = false;
        var search_focus: ?ui.Id = null;
        {
            const pair = ui.div(c).wFull().gap(gap).shrink(0);
            defer pair.end();
            if (wide) _ = pair.row();
            const query = ui.div(c).h(control_h);
            _ = if (wide) query.w(0).grow(1) else query.wFull();
            const search = tr(locale, "Search logs", "搜索日志");
            edited = ui.textField(c, search, &self.query.?, .{ .key = "log-query", .placeholder = search }).changed;
            search_focus = c.preferredFocusWithin(query.id());
            query.end();
            const field = ui.div(c).h(control_h);
            _ = if (wide) field.w(0).grow(1) else field.wFull();
            const trace = tr(locale, "Filter by trace ID", "按跟踪 ID 筛选");
            edited = ui.textField(c, trace, &self.trace.?, .{ .key = "log-trace", .placeholder = trace }).changed or edited;
            field.end();
        }
        const previous_selection = self.selected;
        {
            const controls = ui.div(c).wFull().gap(gap).shrink(0);
            defer controls.end();
            if (wide) _ = controls.row().itemsCenter();
            edited = ui.checkbox(c, tr(locale, "Issues only", "仅显示问题"), &self.issues).clicked or edited;
            const actions = ui.div(c).row().wFull().gap(gap).itemsCenter();
            if (wide) _ = actions.w(0).grow(1);
            defer actions.end();
            if (ui.button(c, tr(locale, "Refresh", "刷新"), .{ .key = "log-refresh", .disabled = self.source == null, .truncate = true }).clicked) {
                self.refresh_requested = true;
            }
            if (ui.button(c, tr(locale, "Open log folder", "打开日志文件夹"), .{
                .key = "log-open",
                .disabled = self.source == null or self.source.?.folder == null,
                .truncate = true,
            }).clicked) self.open_requested = true;
        }
        const trace_query = std.mem.trim(u8, self.trace.?.text(), " \r\t\n");
        const trace_id = data.parseTrace(trace_query);
        const filter: data.Filter = .{
            .query = std.mem.trim(u8, self.query.?.text(), " \r\t\n"),
            .trace = trace_id,
            .trace_invalid = trace_query.len != 0 and trace_id == null,
            .issues = self.issues,
        };
        const rows = if (self.snapshot) |s| s.rows.items else &.{};
        var visible: [2 * data.record_limit]usize = undefined;
        var count: usize = 0;
        for (rows, 0..) |row, index| if (filter.matches(row)) {
            visible[count] = index;
            count += 1;
        };
        const matching = visible[0..count];
        const reset = edited or pending_reveal;
        if (reset) {
            if (self.selected) |i| if (std.mem.findScalar(usize, matching, i) == null) {
                self.selected = null;
            };
        }
        if (edited or previous_selection != self.selected) self.notice = .none;
        self.drawCopy(c, locale, rows, wide);
        const summary = self.status(c, locale, filter.trace_invalid, count, rows.len);
        ui.text(c, summary, .{ .color = c.theme.muted, .wrap = true });

        const row_h = control_h + gap;
        // Leave the usual dock toolbar above the virtual viewport. Short windows can scroll
        // the entire page, but the inner list always has room for several rows.
        const list_h = @max(4 * row_h, height - (if (wide) 6 else @as(f32, 9)) * row_h - 2 * gap);
        self.drawRows(c, locale, rows, matching, row_h, list_h, reset);
        return search_focus;
    }

    fn drawCopy(self: *State, c: *ui.Context, locale: Locale, rows: []const data.Row, wide: bool) void {
        const gap = c.theme.controls.gap;
        const bar = ui.div(c).wFull().gap(gap).shrink(0);
        defer bar.end();
        if (wide) _ = bar.row();
        const line_actions = ui.div(c).row().gap(gap);
        const selected = if (self.selected) |i| rows[i] else null;
        if (ui.button(c, tr(locale, "Copy line", "复制行"), .{
            .key = "log-copy-line",
            .disabled = selected == null or c.clipboard == null,
            .truncate = true,
        }).clicked) {
            self.notice = if (c.clipboard.?.write(selected.?.raw)) .line_copied else .copy_failed;
        }
        const id = if (selected) |row| row.trace else null;
        if (ui.button(c, tr(locale, "Copy trace ID", "复制跟踪 ID"), .{
            .key = "log-copy-trace-id",
            .disabled = id == null or c.clipboard == null,
            .truncate = true,
        }).clicked) {
            var hex: [16]u8 = undefined;
            self.notice = if (c.clipboard.?.write(traceHex(&hex, id.?))) .trace_id_copied else .copy_failed;
        }
        line_actions.end();
        const trace_actions = ui.div(c).row().gap(gap);
        defer trace_actions.end();
        if (ui.button(c, tr(locale, "Copy trace records", "复制完整跟踪"), .{
            .key = "log-copy-trace",
            .disabled = id == null or c.clipboard == null,
            .truncate = true,
        }).clicked) {
            self.notice = .copy_failed;
            const text = self.snapshot.?.traceText(c.alloc(), id.?) catch return;
            if (c.clipboard.?.write(text)) self.notice = .trace_copied;
        }
        if (ui.button(c, tr(locale, "Filter to this trace", "仅显示此跟踪"), .{
            .key = "log-use-trace",
            .disabled = id == null,
            .truncate = true,
        }).clicked) {
            var buf: [16]u8 = undefined;
            self.trace.?.setText(traceHex(&buf, id.?)) catch return;
            self.reveal = true;
        }
    }

    fn drawRows(self: *State, c: *ui.Context, locale: Locale, rows: []const data.Row, matching: []const usize, row_h: f32, height: f32, reset: bool) void {
        if (matching.len == 0) {
            self.row_focus = null;
            return;
        }
        var navigate: ?usize = null;
        if (!reset and c.input.preedit == null and c.input.ime_commit == null) if (self.row_focus) |row| {
            if (row.id == c.focus and row.position < matching.len) {
                const at = row.position;
                navigate = if (c.input.keyPressed(.up, .{})) at -| 1 else if (c.input.keyPressed(.down, .{})) @min(at + 1, matching.len - 1) else if (c.input.keyPressed(.home, .{})) 0 else if (c.input.keyPressed(.end, .{})) matching.len - 1 else null;
            }
        };
        if (navigate) |at| {
            self.selected = matching[at];
            self.notice = .none;
            c.changed = true;
        }
        const reveal: ?ui.ListReveal = if (reset) .{ .index = 0, .alignment = .top } else if (navigate) |i| .{ .index = i } else null;
        const list = ui.virtualListScroll(c, tr(locale, "Recent log records", "最近的日志记录"), matching.len, row_h, height, reveal);
        defer list.end();
        self.row_focus = null;
        for (list.first..list.stop) |position| {
            const index = matching[position];
            const row = rows[index];
            c.keyInt(index);
            const box = ui.div(c).wFull().h(row_h).shrink(0).justifyCenter().px(c.theme.controls.inset).clip().rounded(c.theme.radius);
            defer box.end();
            const label = rowLabel(c.alloc(), locale, row);
            const it = box.interact(.{ .name = label, .cursor = .hand });
            if (it.clicked) {
                self.notice = .none;
                self.selected = index;
            }
            if (navigate == position) c.setFocus(box.id());
            if (c.focus == box.id()) {
                self.row_focus = .{ .id = box.id(), .position = position };
                _ = box.border(c.theme.focus, c.theme.controls.focus_width);
            }
            const selected = self.selected == index;
            c.node(box.index).semantic = .{ .button = .{ .selected = selected } };
            if (selected or it.hovered) _ = box.bg(if (selected) c.theme.surface_pressed else c.theme.surface_hover);
            ui.text(c, label, .{ .mono = true, .truncate = true });
        }
    }

    fn status(self: *const State, c: *ui.Context, locale: Locale, trace_invalid: bool, count: usize, total: usize) []const u8 {
        switch (self.notice) {
            .refresh_failed => return tr(locale, "Could not refresh logs.", "无法刷新日志。"),
            .folder_failed => return tr(locale, "Could not open the log folder.", "无法打开日志文件夹。"),
            .line_copied => return tr(locale, "Log line copied.", "已复制日志行。"),
            .trace_id_copied => return tr(locale, "Trace ID copied.", "已复制跟踪 ID。"),
            .trace_copied => return tr(locale, "All retained records for this trace were copied.", "已复制此跟踪的所有保留记录。"),
            .copy_failed => return tr(locale, "Could not copy logs to the clipboard.", "无法将日志复制到剪贴板。"),
            .none => {},
        }
        if (trace_invalid) return tr(locale, "Enter a 16-digit hexadecimal trace ID.", "请输入 16 位十六进制跟踪 ID。");
        if (self.source == null and self.snapshot == null) return tr(locale, "Logs are unavailable in this session.", "此会话无法使用日志。");
        if (self.snapshot == null) return tr(locale, "Loading recent logs…", "正在加载最近的日志…");
        const partial = self.snapshot.?.partial;
        if (count == 0) return if (partial)
            tr(locale, "No matching records. Some log files could not be read.", "没有匹配的记录。部分日志文件无法读取。")
        else if (total == 0)
            tr(locale, "No recent log records.", "暂无最近的日志记录。")
        else
            tr(locale, "No matching log records.", "没有匹配的日志记录。");
        return c.alloc().print("{d}{s}{d}{s}{s}", .{
            count,
            tr(locale, " of ", " / "),
            total,
            tr(locale, " recent records", " 条最近记录"),
            if (partial) tr(locale, " · Some log files could not be read.", " · 部分日志文件无法读取。") else "",
        }) catch "";
    }
};

fn traceHex(buf: *[16]u8, id: data.Trace) []const u8 {
    return std.fmt.bufPrint(buf, "{x:0>16}", .{id}) catch unreachable;
}

fn rowLabel(a: std.mem.Allocator, locale: Locale, row: data.Row) []const u8 {
    // The native accessibility and paint trees can outlive a host snapshot refresh.
    if (!row.malformed()) return a.dupe(u8, row.raw) catch "";
    const marker = tr(locale, "Unparsed log line", "未解析的日志行");
    if (std.unicode.utf8ValidateSlice(row.raw) and std.mem.indexOfScalar(u8, row.raw, 0) == null)
        return a.print("{s}: {s}", .{ marker, row.raw }) catch marker;
    // Make arbitrary malformed bytes safe for the text renderer and accessibility APIs.
    return a.print("{s}: {f}", .{ marker, std.ascii.hexEscape(row.raw, .lower) }) catch marker;
}
