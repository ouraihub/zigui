//! Navigation results borrow no transport or preview state.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const Position = @import("autocode_language_contract").State.Position;
const E = @import("autocode_settings_contract").editor;
const Dialog = @typeInfo(@TypeOf(ui.dialog)).@"fn".return_type.?;

pub const Mode = enum { multi_buffer, picker };
pub const max_radius = 32; // Match the project search excerpt limit.
pub const max_line_bytes = 512;

pub const Row = struct {
    path: []const u8,
    point: Position,
    hash: [32]u8,
    draft: bool,
    first_line: usize = 0,
    lines: []const []const u8 = &.{},

    pub fn outlineLabel(self: Row, a: std.mem.Allocator) ![]const u8 {
        const line: usize = self.point.line;
        if (line >= self.first_line and line - self.first_line < self.lines.len) {
            const text = std.mem.trim(u8, self.lines[line - self.first_line], " \t\r");
            if (text.len != 0) return a.print("{d}:{d}  {s}", .{ @as(u64, self.point.line) + 1, @as(u64, self.point.character) + 1, text });
        }
        return a.print("{d}:{d}", .{ @as(u64, self.point.line) + 1, @as(u64, self.point.character) + 1 });
    }
};

pub const Results = struct {
    arena: std.heap.ArenaAllocator,
    mode: Mode,
    generation: u64,
    references: bool,
    rows: []const Row,
    open: bool = true,
    active: bool = true,
    preview: bool = false,
    picked: ?usize = null,
    selected: usize = 0,
    last_click: ?usize = null,
    expanded: bool = false,
    reveal: bool = true,

    pub fn multiBufferActive(self: *const Results) bool {
        return self.mode == .multi_buffer and self.open and self.active;
    }

    /// Keep navigation on the host's generation, privacy and content-validation path.
    pub fn openFromOutline(self: *Results, c: *ui.Context, index: usize) void {
        if (self.multiBufferActive() and index < self.rows.len) self.choose(c, null, index);
    }

    pub fn update(self: *Results, c: *ui.Context, locale: Locale, prefs: *const E.Settings, height: f32) void {
        if (self.mode == .picker) {
            const popup = ui.dialog(c, "definition-results-picker", &self.open, .{ .w = 640, .h = 365 }) orelse return;
            defer popup.end();
            popup.setName(self.title(locale));
            self.draw(c, locale, prefs, @min(365, c.size.h) - 3 * c.theme.controls.gap, popup);
        } else if (self.multiBufferActive()) {
            self.draw(c, locale, prefs, height, null);
        }
    }

    /// A short label shared by the result tab and result pane.
    pub fn title(self: Results, locale: Locale) []const u8 {
        return if (self.references) local(locale, "References", "引用") else local(locale, "Definitions", "定义");
    }

    fn draw(self: *Results, c: *ui.Context, locale: Locale, prefs: *const E.Settings, height: f32, popup: Dialog) void {
        const excerpts = self.mode == .multi_buffer;
        const controls = c.theme.controls;
        const line_h = c.text.lineHeight(.{ .size = c.theme.font_size });
        const button_h = line_h + 2 * controls.button_pad_y + controls.gap;
        const extra: usize = @intFromFloat(prefs.number(.expand_excerpt_lines, null));
        if (popup != null) {
            if (c.input.keyPressed(.up, .{}) or c.input.keyPressed(.down, .{})) {
                self.selected = if (c.input.keyPressed(.up, .{}))
                    (self.selected + self.rows.len - 1) % self.rows.len
                else
                    (self.selected + 1) % self.rows.len;
                self.reveal = true;
                c.changed = true;
            }
        }
        {
            const header = ui.div(c).row().wFull().itemsCenter().gap(controls.gap);
            defer header.end();
            ui.text(c, self.title(locale), .{ .weight = .semibold });
            if (ui.button(c, local(locale, "Open selected", "打开所选结果"), .{ .key = "open-definition-result" }).clicked) {
                self.choose(c, popup, self.selected);
                return;
            }
            if (excerpts and extra != 0 and ui.button(c, if (self.expanded)
                local(locale, "Collapse context", "收起上下文")
            else
                local(locale, "Expand context", "展开上下文"), .{ .key = "expand-definition-context" }).clicked)
            {
                self.expanded = !self.expanded;
                self.reveal = true;
            }
            if (ui.button(c, local(locale, "Close", "关闭"), .{ .key = "close-definition-results", .variant = .ghost }).clicked) {
                if (popup) |dialog| dialog.dismiss() else self.open = false;
                c.changed = true;
                return;
            }
        }
        if (popup) |dialog| if (c.focus == 0) {
            c.setFocus(c.preferredFocusWithin(dialog.panel.id()) orelse 0);
        };
        const context: usize = @intFromFloat(prefs.number(.excerpt_context_lines, null));
        const radius = @min(max_radius, context + if (self.expanded) extra else 0);
        const row_h = (if (excerpts) @as(f32, @floatFromInt(2 + 2 * radius)) else 1) * line_h + 2 * controls.inset;
        const list = ui.virtualListReveal(c, "definition-results", self.rows.len, row_h, @max(0, height - button_h), if (self.reveal) self.selected else null);
        defer list.end();
        if (list.stop != 0) self.reveal = false;
        for (self.rows[list.first..list.stop], list.first..) |row, index| {
            c.keyInt(index);
            const box = ui.div(c).wFull().h(row_h).shrink(0).gap(0).px(controls.gap).py(controls.inset).clip();
            defer box.end();
            const label = c.alloc().print("{s}:{d}:{d}", .{ row.path, @as(u64, row.point.line) + 1, @as(u64, row.point.character) + 1 }) catch @panic("definition label");
            const response = box.interact(.{ .name = label, .focusable = false, .preserve_focus = true });
            c.node(box.index).semantic = .{ .button = .{ .selected = self.selected == index } };
            if (response.hovered or self.selected == index) _ = box.bg(c.theme.surface_hover);
            ui.text(c, label, .{ .truncate = true });
            if (excerpts) for (row.lines, row.first_line..) |line, number| {
                const target: usize = row.point.line;
                if (number + radius < target or number > target + radius) continue;
                ui.textf(c, .{ .mono = true, .truncate = true, .color = if (number == target) c.theme.text else c.theme.muted }, "{d}  {s}", .{ number + 1, line });
            };
            if (!response.clicked) continue;
            self.selected = index;
            if (!excerpts or (self.last_click == index and c.input.double_click and prefs.choice(E.DoubleClick, .double_click_in_multibuffer, null) != .select)) {
                self.choose(c, popup, index);
                return;
            }
            self.last_click = index;
            c.changed = true;
        }
    }

    fn choose(self: *Results, c: *ui.Context, popup: Dialog, index: usize) void {
        self.picked = index;
        if (popup) |dialog| dialog.dismiss() else self.open = false;
        c.changed = true;
    }
};

fn local(locale: Locale, en: []const u8, zh: []const u8) []const u8 {
    return if (locale == .zh_cn) zh else en;
}

test "LSP location settings select multibuffer and picker" {
    const t = std.testing;
    var prefs: E.Settings = .{};
    try t.expectEqual(Mode.multi_buffer, prefs.choice(Mode, .lsp_results_location, null));
    prefs.global[@backingInt(E.Id.lsp_results_location)] = .{ .choice = 1 };
    try t.expectEqual(Mode.picker, prefs.choice(Mode, .lsp_results_location, null));
}

test "LSP references show read-only excerpts or a keyboard picker" {
    const t = std.testing;
    const Model = struct {
        result: Results,
        prefs: E.Settings = .{},
        fn frame(model: *@This(), c: *ui.Context) void {
            model.result.update(c, .en, &model.prefs, 320);
        }
    };
    var model: Model = .{ .result = .{
        .arena = .init(t.allocator),
        .mode = .multi_buffer,
        .generation = 1,
        .references = true,
        .rows = &.{
            .{ .path = "a.zig", .point = .{}, .hash = @splat(0), .draft = false, .lines = &.{ "target", "after" } },
            .{ .path = "b.zig", .point = .{ .character = 2 }, .hash = @splat(0), .draft = false },
        },
    } };
    defer model.result.arena.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 800, .h = 500 } });
    defer tester.deinit();
    const view = ui.View.init(&model, Model.frame);
    tester.frame(view);
    try tester.expectText("References");
    try tester.expectText("1  target");
    try tester.click("b.zig:1:3");
    try t.expectEqual(@as(?usize, null), model.result.picked);
    try tester.click("Open selected");
    try t.expectEqual(@as(?usize, 1), model.result.picked);

    model.result.mode = .picker;
    model.result.open = true;
    model.result.picked = null;
    model.result.selected = 0;
    tester.frame(view);
    try t.expect(!tester.has("1  target"));
    tester.key(.down, .{});
    tester.key(.enter, .{});
    try t.expectEqual(@as(?usize, 1), model.result.picked);
}
