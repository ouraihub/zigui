//! Applies project tree intents on the host after editing and trust handling.
const std = @import("std");
const Workbench = @import("../../workbench.zig").Workbench;
const files = @import("autocode_project").editor_file;
const trust = @import("workspace_trust.zig");
const editor = @import("../editor/workspace_editor.zig");
const samePath = @import("../editor/workspace_recovery.zig").samePath;
const TreeRequest = @FieldType(@FieldType(@FieldType(Workbench, "shell"), "workspace"), "tree_state").Request;
const path = std.Io.Dir.path;
const Settings = @import("autocode_settings_contract").editor;

pub fn handle(app: *Workbench) bool {
    const actions = &app.shell.workspace.tree_state.actions;
    const req = actions.request orelse return false;
    actions.request = null;
    defer req.deinit(app.allocator);
    applyTree(app, req) catch |err| {
        actions.result = switch (err) {
            error.RestrictedWorkspace, error.RestrictedPath, error.InvalidLocation => .restricted,
            error.DirtyDraft => .dirty,
            error.PathAlreadyExists => .exists,
            else => .failed,
        };
    };
    app.window.waker().wake();
    return true;
}

pub fn createFile(app: *Workbench, relative: []const u8) !void {
    const root = app.workspace_path orelse return error.InvalidLocation;
    const policy: TreePolicy = .{ .app = app };
    if (!files.validRelative(relative) or app.editor.find(relative) != null) return error.InvalidLocation;
    if (!trust.validateExecutionRoot(app)) return error.RestrictedWorkspace;
    if (!policy.permits(relative)) return error.RestrictedWorkspace;
    try files.saveCopy(app.io, root, relative, "");
    refresh(app);
    if (app.config.editor.flag(.project_panel_auto_open_on_create, null)) app.openPreview(relative, null);
}

/// Copy regular local files dropped on the active project pane, without overwriting.
pub fn filesDropped(ptr: *anyopaque, point: @import("zigui_ui").Point, paths: []const []const u8) void {
    const app: *Workbench = @ptrCast(@alignCast(ptr));
    const shell = &app.shell;
    const tree = &shell.workspace.tree_state;
    const c = &app.window.ctx;
    if (shell.workspace.status != .ready or !shell.panelSelected(.project) or shell.settingsOpen() or shell.menu.open or
        c.modal_scope != std.math.maxInt(u32) or !app.config.editor.flag(.project_panel_drag_and_drop, null)) return;
    const pane = tree.drop_pane orelse return;
    const rect = c.rectOf(pane) orelse return;
    if (!rect.contains(point)) return;
    const root = app.workspace_path orelse return;
    if (!trust.validateExecutionRoot(app)) return;
    const dir = dropDirectory(app, point) orelse return;
    const policy: TreePolicy = .{ .app = app };
    var budget: u64 = 64 * 1024 * 1024;
    var changed = false;
    tree.actions.result = null;
    for (paths) |source| {
        const dest = importDrop(app, root, dir, source, policy, &budget) catch |err| {
            tree.actions.result = switch (err) {
                error.RestrictedPath, error.InvalidPath, error.NotRegularFile => .restricted,
                error.PathAlreadyExists => .exists,
                error.DirtyDraft => .dirty,
                else => .failed,
            };
            continue;
        };
        defer app.allocator.free(dest);
        if (!changed and app.config.editor.flag(.project_panel_auto_open_on_drop, null)) app.openPreview(dest, null);
        changed = true;
    }
    if (changed) refresh(app);
    app.window.waker().wake();
}

fn dropDirectory(app: *const Workbench, point: @import("zigui_ui").Point) ?[]const u8 {
    const c = &app.window.ctx;
    const space = &app.shell.workspace;
    var i = c.hits.items.len;
    while (i != 0) {
        i -= 1;
        const hit = c.hits.items[i];
        if (!hit.rect.contains(point)) continue;
        const index = c.seen.get(hit.id) orelse return "";
        const name = c.nodes.items[index].name orelse return "";
        for (space.entries) |entry| {
            if (!std.mem.eql(u8, entry.id, name)) continue;
            if (entry.linked) return null;
            return if (entry.kind == .directory) entry.id else parentPath(entry.id);
        }
        break;
    }
    return "";
}

fn importDrop(app: *Workbench, root: []const u8, dir: []const u8, source: []const u8, policy: TreePolicy, budget: *u64) ![]u8 {
    if (path.getWin32PathType(u8, source) != .drive_absolute or source.len <= 3) return error.InvalidPath;
    var storage: [4096]u8 = undefined;
    if (source.len - 3 > storage.len) return error.InvalidPath;
    const relative = storage[0 .. source.len - 3];
    for (source[3..], relative) |ch, *out| out.* = if (ch == '\\') '/' else ch;
    if (!policy.permits(relative)) return error.RestrictedPath;
    const name = path.basename(source);
    const dest = if (dir.len == 0) try app.allocator.dupe(u8, name) else try std.fmt.allocPrint(app.allocator, "{s}/{s}", .{ dir, name });
    errdefer app.allocator.free(dest);
    if (!policy.permits(dest)) return error.RestrictedPath;
    if (hasDraft(app, dest)) return error.DirtyDraft;
    try files.importFile(app.io, root, app.workspace_trust.inode, source, dest, budget);
    return dest;
}

fn refresh(app: *Workbench) void {
    if (app.worker) |worker| @import("workspace_scan_host.zig").configure(app, worker);
}

const TreePolicy = struct {
    app: *Workbench,

    pub fn permits(self: TreePolicy, relative: []const u8) bool {
        var end = relative.len;
        while (end != 0) {
            if (@import("workspace_private.zig").private(self.app.config.general, relative[0..end])) return false;
            end = std.mem.lastIndexOfScalar(u8, relative[0..end], '/') orelse 0;
        }
        return true;
    }
};

fn parentPath(relative: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, relative, '/')) |slash| relative[0..slash] else "";
}

fn inside(parent: []const u8, child: []const u8) bool {
    return samePath(parent, child) or (child.len > parent.len and child[parent.len] == '/' and samePath(parent, child[0..parent.len]));
}

fn hasDraft(app: *const Workbench, relative: []const u8) bool {
    for (app.editor.buffers.items) |buffer| {
        if (inside(relative, buffer.path) and (buffer.dirty or buffer.revision != buffer.value.revision)) return true;
    }
    return false;
}

/// A former path must not retain a live preview or clean editor buffer.
fn retireTreePath(app: *Workbench, source: []const u8) void {
    const space = &app.shell.workspace;
    const active = if (app.selected) |selected| inside(source, selected) else false;
    var i = app.shell.center.tabs.list.items.len;
    while (i != 0) {
        i -= 1;
        const tab = app.shell.center.tabs.list.items[i];
        if (!inside(source, tab.path) or (active and samePath(app.selected.?, tab.path))) continue;
        app.shell.center.removeDocument(&app.shell, app.allocator, i, false);
    }
    if (space.open_request) |pending| {
        if (inside(source, pending)) space.open_request = null;
    }
    if (active) {
        app.language.deselect(&space.lsp);
        app.definition_target = null;
        app.preview_position = null;
        _ = app.generation.next();
        _ = app.document_generation.next();
        app.shell.center.closeDeleted(&app.shell, app.allocator);
        app.allocator.free(app.selected.?);
        app.selected = null;
        space.selection = null;
        @import("../editor/workspace_preview.zig").clearPreview(app);
        space.preview = .none;
        editor.selected(app);
    }
}

fn applyTree(app: *Workbench, req: TreeRequest) !void {
    const root = app.workspace_path orelse return error.InvalidLocation;
    if (!trust.validateExecutionRoot(app)) return error.RestrictedWorkspace;
    if (req.action == .drop and !app.config.editor.flag(.project_panel_drag_and_drop, null)) return error.RestrictedWorkspace;
    const actions = &app.shell.workspace.tree_state.actions;
    const source = req.item.path;
    const kind: files.TreeKind = switch (req.item.kind) {
        .file => .file,
        .directory => .directory,
    };
    const policy: TreePolicy = .{ .app = app };
    const inode = app.workspace_trust.inode;
    if (req.action != .create and !policy.permits(source)) return error.RestrictedWorkspace;
    if (req.action != .create and hasDraft(app, source)) return error.DirtyDraft;
    switch (req.action) {
        .copy, .cut => {
            try files.applyTree(app.allocator, app.io, root, inode, .inspect, kind, source, "", policy);
            actions.remember(app.allocator, source, req.item.kind, req.action == .cut);
            return;
        },
        .delete => {
            try files.applyTree(app.allocator, app.io, root, inode, .trash, kind, source, "", policy);
            refresh(app);
            retireTreePath(app, source);
            if (actions.clipboard) |clip| if (inside(source, clip.path)) actions.clearClipboard(app.allocator);
            actions.result = .trashed;
            return;
        },
        else => {},
    }

    const basename = source[if (parentPath(source).len == 0) 0 else parentPath(source).len + 1..];
    const extension = if (kind == .file) path.extension(basename) else "";
    const stem = basename[0 .. basename.len - extension.len];
    const dir = switch (req.action) {
        .create => source,
        .paste, .drop => req.name,
        else => parentPath(source),
    };
    const moving = req.action == .rename or req.moving;
    // Copying into the same folder is a duplicate; moving there does nothing.
    const duplicate = req.action == .duplicate or (req.action == .paste and !moving and samePath(dir, parentPath(source)));
    if (kind == .directory and source.len != 0 and req.action != .create and inside(source, dir)) return error.InvalidLocation;
    var count: usize = 1;
    while (count <= 100) : (count += 1) {
        const name = if (duplicate) try (if (count == 1)
            std.fmt.allocPrint(app.allocator, "{s} copy{s}", .{ stem, extension })
        else
            std.fmt.allocPrint(app.allocator, "{s} copy {d}{s}", .{ stem, count, extension })) else null;
        defer if (name) |owned| app.allocator.free(owned);
        const leaf = name orelse if (req.action == .create or req.action == .rename) req.name else basename;
        if (!files.validTreeName(leaf)) return error.InvalidLocation;
        const destination = if (dir.len == 0) leaf else try std.fmt.allocPrint(app.allocator, "{s}/{s}", .{ dir, leaf });
        defer if (dir.len != 0) app.allocator.free(destination);
        if (!policy.permits(destination)) return error.RestrictedWorkspace;
        if (samePath(source, destination)) {
            actions.result = .unchanged;
            return;
        }
        if (hasDraft(app, destination)) return error.DirtyDraft;
        files.applyTree(app.allocator, app.io, root, inode, if (req.action == .create) .create else if (moving) .move else .copy, kind, source, destination, policy) catch |err| {
            if (err == error.PathAlreadyExists and duplicate) continue;
            return err;
        };
        refresh(app);
        if (moving) {
            retireTreePath(app, source);
            if (actions.clipboard) |clip| if (inside(source, clip.path)) actions.clearClipboard(app.allocator);
        }
        const auto_open = switch (req.action) {
            .paste, .duplicate => app.config.editor.flag(.project_panel_auto_open_on_paste, null),
            .drop => app.config.editor.flag(.project_panel_auto_open_on_drop, null),
            else => false,
        };
        if (auto_open and kind == .file) {
            app.shell.workspace.open_request = null;
            app.openPreview(destination, null);
        }
        return;
    }
    return error.PathAlreadyExists;
}

pub fn testActions(app: *Workbench, dir: std.Io.Dir) !void {
    const t = std.testing;
    const actions = &app.shell.workspace.tree_state.actions;
    const prefs = &app.config.editor.global;
    actions.queue(app.allocator, .create, "src", .directory, "target", false);
    try t.expect(handle(app));
    try t.expectEqual(.directory, (try dir.statFile(app.io, "first/src/target", .{})).kind);
    prefs[@backingInt(Settings.Id.project_panel_auto_open_on_paste)] = .{ .flag = true };
    actions.queue(app.allocator, .copy, "src/甲.txt", .file, "", false);
    try t.expect(handle(app));
    try t.expectEqualStrings("opened.txt", app.selected.?);
    actions.queue(app.allocator, .paste, actions.clipboard.?.path, .file, "src/target", false);
    try t.expect(handle(app));
    try t.expectEqualStrings("src/target/甲.txt", app.selected.?);
    try t.expectEqual(.file, (try dir.statFile(app.io, "first/src/target/甲.txt", .{})).kind);
    actions.queue(app.allocator, .rename, "src/target/甲.txt", .file, "secrets.yml", false);
    try t.expect(handle(app));
    try t.expectEqual(.restricted, actions.result.?);
    actions.queue(app.allocator, .paste, "src/甲.txt", .file, "src/target", false);
    try t.expect(handle(app));
    try t.expectEqual(.exists, actions.result.?);
    actions.queue(app.allocator, .duplicate, "src/甲.txt", .file, "", false);
    try t.expect(handle(app));
    try t.expectEqualStrings("src/甲 copy.txt", app.selected.?);
    actions.queue(app.allocator, .cut, "src/甲 copy.txt", .file, "", false);
    try t.expect(handle(app));
    try t.expect(actions.cut);
    actions.queue(app.allocator, .paste, actions.clipboard.?.path, .file, "src/target", actions.cut);
    try t.expect(handle(app));
    try t.expect(actions.clipboard == null);
    try t.expectEqualStrings("src/target/甲 copy.txt", app.selected.?);
    try t.expectError(error.FileNotFound, dir.statFile(app.io, "first/src/甲 copy.txt", .{}));
    prefs[@backingInt(Settings.Id.project_panel_auto_open_on_drop)] = .{ .flag = true };
    prefs[@backingInt(Settings.Id.project_panel_drag_and_drop)] = .{ .flag = false };
    actions.queue(app.allocator, .drop, "src/new.txt", .file, "src/target", true);
    try t.expect(handle(app));
    try t.expectEqual(.restricted, actions.result.?);
    prefs[@backingInt(Settings.Id.project_panel_drag_and_drop)] = .{ .flag = true };
    actions.queue(app.allocator, .drop, "src/new.txt", .file, "src", true);
    try t.expect(handle(app));
    try t.expectEqual(.unchanged, actions.result.?);
    try t.expectEqualStrings("src/target/甲 copy.txt", app.selected.?);
    actions.queue(app.allocator, .drop, "src/new.txt", .file, "src/target", true);
    try t.expect(handle(app));
    try t.expectEqualStrings("src/target/new.txt", app.selected.?);
    var draft = try @import("../editor/workspace_editor_buffer.zig").Buffer.init(app.allocator, .{
        .path = "src/target/new.txt",
        .text = "draft",
        .base = files.digest(""),
        .bom = false,
        .crlf = false,
    }, null, app.editor.nextGeneration());
    draft.dirty = true;
    try app.editor.buffers.append(app.allocator, draft);
    actions.queue(app.allocator, .delete, "src/target", .directory, "", false);
    try t.expect(handle(app));
    try t.expectEqual(.dirty, actions.result.?);
    var removed = app.editor.buffers.pop().?;
    removed.deinit(app.allocator);
    actions.queue(app.allocator, .delete, "src/target", .directory, "", false);
    try t.expect(handle(app));
    try t.expectEqual(.trashed, actions.result.?);
    try t.expectError(error.FileNotFound, dir.statFile(app.io, "first/src/target", .{}));
    try t.expectEqual(.directory, (try dir.statFile(app.io, "first/.zigui-trash", .{})).kind);
}
