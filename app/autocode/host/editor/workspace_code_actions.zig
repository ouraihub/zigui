//! Applies explicitly selected plain text edits to the active draft only.
const std = @import("std");
const Workbench = @import("../../workbench.zig").Workbench;
const files = @import("autocode_project").editor_file;
const uri = @import("../../lsp/protocol/uri.zig");
const trust = @import("../workspace/workspace_trust.zig");

pub fn apply(app: *Workbench) void {
    const space = &app.shell.workspace;
    const picked = space.lsp.apply_action orelse return;
    space.lsp.apply_action = null;
    const edit = space.edit orelse return;
    if (space.edit_read_only or space.edit_private or space.masked or space.edit_composing or
        edit.revision != picked.request.revision or space.lsp.status != .ready) return;
    const result = space.lsp.assist_result orelse return;
    if (picked.request.kind != .actions or !std.meta.eql(result.request, picked.request) or picked.index >= result.actions.len) return;
    const root = trust.executionRoot(app) orelse return;
    const path = app.selected orelse return;
    if (!files.validRelative(path)) return;
    const action = result.actions[picked.index];
    var storage: [32 * 1024]u8 = undefined;
    const relative = uri.relative(root, action.uri, &storage) orelse return;
    if (!std.mem.eql(u8, relative, path) or !trust.validateExecutionRoot(app)) return;
    const before = edit.text();
    const text = @import("save/format.zig").apply(app.allocator, before, action.edits) catch {
        space.edit_note = .invalid_edit;
        app.window.waker().wake();
        return;
    };
    defer app.allocator.free(text);
    edit.replace(.{ .start = 0, .end = before.len }, text, .{ .start = 0, .end = 0 }) catch {
        space.edit_note = .invalid_edit;
    };
    app.window.waker().wake();
}
