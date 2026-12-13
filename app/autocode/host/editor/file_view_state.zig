//! Bounded pane-local history. Never stores source text or private file state.
const std = @import("std");
const ui = @import("zigui_ui");
const files = @import("autocode_project").editor_file;
const samePath = @import("workspace_recovery.zig").samePath;
const Workbench = @import("../../workbench.zig").Workbench;

pub const History = struct {
    const Entry = struct { path: []u8, digest: files.Digest, view: ui.TextFieldViewState };
    const capacity = 64;
    list: std.ArrayList(Entry) = .empty,

    pub fn clear(self: *History, allocator: std.mem.Allocator) void {
        for (self.list.items) |entry| allocator.free(entry.path);
        self.list.deinit(allocator);
        self.list = .empty;
    }

    fn record(self: *History, allocator: std.mem.Allocator, path: []const u8, digest: files.Digest, view: ui.TextFieldViewState) !void {
        for (self.list.items, 0..) |entry, i| {
            if (!samePath(entry.path, path)) continue;
            const previous = self.list.orderedRemove(i);
            self.list.appendAssumeCapacity(.{ .path = previous.path, .digest = digest, .view = view });
            return;
        }
        const owned = try allocator.dupe(u8, path);
        errdefer allocator.free(owned);
        if (self.list.items.len == capacity) allocator.free(self.list.orderedRemove(0).path);
        try self.list.append(allocator, .{ .path = owned, .digest = digest, .view = view });
    }
};

pub fn remember(app: *Workbench) void {
    if (!app.config.editor.flag(.restore_on_file_reopen, null)) return;
    const space = &app.shell.workspace;
    const edit = space.edit orelse return;
    if (space.edit_private or space.masked or space.view_revision != edit.revision) return;
    const path = app.selected orelse return;
    app.file_views.record(app.allocator, path, files.digest(edit.text()), space.view_state) catch return;
}

pub fn restore(app: *Workbench) void {
    if (!app.config.editor.flag(.restore_on_file_reopen, null)) return;
    const space = &app.shell.workspace;
    const edit = space.edit orelse return;
    if (space.edit_private or space.masked) return;
    const path = app.selected orelse return;
    for (app.file_views.list.items) |entry| {
        if (!samePath(path, entry.path)) continue;
        // Byte positions and folds belong to the exact text they were captured from.
        if (std.mem.eql(u8, &entry.digest, &files.digest(edit.text()))) space.restore_view = entry.view;
        return;
    }
}
