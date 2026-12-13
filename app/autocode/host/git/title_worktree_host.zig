//! Owns the title-bar picker snapshot and its trusted Git metadata reads.
const std = @import("std");
const Workbench = @import("../../workbench.zig").Workbench;
const worktrees = @import("autocode_project").git_worktrees;
const trust = @import("../workspace/workspace_trust.zig");

pub fn updateTitle(app: *Workbench) void {
    const shell = &app.shell;
    app.linked_title = null;
    shell.git_branch = null;
    shell.git_worktree = null;
    if (app.startup_title_pending or app.config.editor.flag(.git_disable_git, null)) return;
    if (app.git_branch.name()) |branch| {
        shell.git_branch = branch;
        shell.git_worktree = "main";
        return;
    }
    const root_path = trust.executionRoot(app) orelse return;
    const root = std.Io.Dir.openDirAbsolute(app.io, root_path, .{ .follow_symlinks = false }) catch return;
    defer root.close(app.io);
    if ((root.stat(app.io) catch return).inode != app.workspace_trust.inode) return;
    app.linked_title = worktrees.linkedHead(app.allocator, app.io, root_path, root);
    if (app.linked_title) |*linked| {
        shell.git_branch = linked.branch.name();
        shell.git_worktree = linked.name[0..linked.name_len];
    }
}

pub fn resetPicker(app: *Workbench) void {
    // Keep the anchor until the closed popup has restored keyboard focus.
    const picker = &app.shell.title_worktrees;
    picker.* = .{ .anchor = picker.anchor };
    if (app.title_worktree_data) |*data| data.deinit();
    app.title_worktree_data = null;
}

pub fn loadPicker(app: *Workbench) void {
    const picker = &app.shell.title_worktrees;
    if (!picker.load) return;
    picker.load = false;
    if (!picker.open) return;
    const root = trust.executionRoot(app) orelse return;
    if (!trust.validateExecutionRoot(app)) return;
    if (app.title_worktree_data) |*old| old.deinit();
    app.title_worktree_data = worktrees.read(app.allocator, app.io, root) catch null;
    if (app.title_worktree_data) |*data| {
        picker.entries = data.entries;
        picker.current = data.current;
    } else picker.failed = true;
    app.window.waker().wake();
}
