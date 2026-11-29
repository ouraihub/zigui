//! Saved models panel, discovery picker and model settings on the workbench.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("root.zig").Locale;
const widgets = @import("page_widgets.zig");
const t = widgets.t;
const section = widgets.section;
const searchField = widgets.searchField;
const iconAction = widgets.iconAction;
const message = widgets.message;
const model_editor = @import("root.zig");
const picker = @import("model_picker.zig");
const saved_list = @import("saved_models.zig");
const catalog = @import("catalog.zig");
const Frame = @import("page_types.zig").Frame;
const Status = @import("page_types.zig").Status;

const Props = struct {
    width: f32,
    editor: *model_editor.State,
    filter: *usize,
    line_index: usize,
    has_key_draft: bool,
};

pub const State = struct {
    saved_models: saved_list.State = .{},
    model_search: ui.EditBuffer,

    pub fn init(a: std.mem.Allocator) State {
        return .{ .model_search = .init(a) };
    }

    pub fn deinit(self: *State) void {
        self.model_search.deinit();
    }

    pub fn reset(self: *State) !void {
        self.saved_models = .{};
        try self.model_search.setText("");
    }

    pub fn draw(self: *State, c: *ui.Context, l: Locale, p: catalog.Provider, frame: Frame, props: Props) void {
        const box = section(c);
        defer box.end();
        {
            const compact = props.width < 400;
            const header = ui.div(c).wFull().gap(4);
            defer header.end();
            if (!compact) _ = header.row().itemsCenter();
            const filters = ui.div(c).row().itemsCenter().gap(4);
            if (compact) _ = filters.wFull() else _ = filters.w(0).grow(1);
            ui.text(c, t(l, "Models", "模型"), .{ .weight = .semibold });
            const folded = self.saved_models.allFolded(p);
            if (ui.iconButton(c, "fold-models", if (folded) t(l, "Expand all groups", "展开全部分组") else t(l, "Collapse all groups", "收起全部分组"), .chevrons, .{ .size = 22, .disabled = p.models.len == 0 }).clicked) self.saved_models.setAll(p, !folded);
            searchField(c, "model-search", t(l, "Search name or ID…", "搜索名称或 ID…"), &self.model_search, 160);
            const types = [_][]const u8{ t(l, "All", "全部"), t(l, "Vision", "视觉"), t(l, "Reasoning", "推理"), t(l, "Tools", "工具") };
            if (ui.select(c, t(l, "Filter models", "筛选模型"), &types, props.filter.*, .{ .key = "capabilities", .width = 88, .compact = true, .disabled = frame.blocked() }).picked) |filter| props.filter.* = filter;
            filters.end();
            const actions = ui.div(c).row().itemsCenter().gap(4).shrink(0);
            defer actions.end();
            if (compact) _ = actions.wFull().justifyEnd();
            if (iconAction(c, "sync", t(l, "Sync models", "同步模型"), .refresh, frame.blocked() or props.line_index >= p.lines.len or p.enabledKeyCount() == 0 or props.has_key_draft, false)) frame.action.* = .{ .sync = .{ .id = p.id, .index = props.line_index } };
            if (ui.iconButton(c, "add-model", t(l, "Add model", "添加模型"), .plus, .{ .size = 24, .disabled = frame.blocked() }).clicked) openSettings(props.editor, frame.status, null, .{});
        }
        if (saved_list.draw(&self.saved_models, c, l, p, self.model_search.text(), props.filter.*, frame.blocked())) |intent| switch (intent) {
            .remove => |id| frame.action.* = .{ .remove_model = .{ .id = p.id, .model = id } },
            .remove_group => |group| frame.action.* = .{ .remove_model_group = .{ .id = p.id, .group = group } },
            .edit => |id| openSettings(props.editor, frame.status, id, p.model(id).?.settings),
        };
    }
};

fn openSettings(editor: *model_editor.State, status: *Status, id: ?[]const u8, settings: model_editor.Settings) void {
    editor.show(id, settings) catch {
        status.* = .storage_failed;
        return;
    };
    status.* = .idle;
}

pub fn drawDialogs(c: *ui.Context, l: Locale, p: catalog.Provider, frame: Frame, discovery: *picker.State, editor: *model_editor.State) void {
    const failure = switch (frame.status.*) {
        .storage_failed, .invalid_input, .model_limit, .catalog_changed => message(frame.status.*, l),
        else => null,
    };
    if (discovery.draw(c, l, p, frame.blocked(), failure)) |intent| frame.action.* = .{ .pick_models = .{ .id = p.id, .intent = intent } };
    const editor_notice = switch (frame.status.*) {
        .storage_failed, .invalid_input, .invalid_model_settings, .model_limit, .catalog_changed, .duplicate, .model_id_copied, .model_id_copy_failed => message(frame.status.*, l),
        else => null,
    };
    if (editor.draw(c, "model-settings", l, editor_notice, frame.blocked())) |intent| frame.action.* = switch (intent) {
        .save => |x| .{ .save_model = .{ .id = p.id, .model_id = x.model_id, .settings = x.settings, .create = x.create } },
        .copy => |id| .{ .copy_model_id = id },
    };
}
