//! Dispatch Markdown gestures after layout; no file or browser access from the renderer.
const std = @import("std");
const ui = @import("zigui_ui");
const shell = @import("autocode_shell");
const project = @import("autocode_project");
const Workbench = @import("../../workbench.zig").Workbench;
const trust = @import("../workspace/workspace_trust.zig");
const web = @import("../../platform/windows/system/links.zig");
const paths = @import("markdown_paths.zig");

const Target = union(enum) {
    web: usize,
    file: struct { len: usize, anchor: ?u64 = null, line: ?usize = null },
    invalid,
};

pub const State = struct {
    images: @import("markdown_images.zig").Cache = .{},
    storage: [paths.capacity]u8 = undefined,
    target: ?Target = null,

    /// Publish frame-safe callbacks, dropping any unconsumed gesture from a canceled frame.
    pub fn beforeFrame(self: *State, app: *Workbench) void {
        self.target = null;
        self.images.beforeFrame(app);
        const resources: shell.Markdown.Resources = .{
            .context = self,
            .image = lookup,
            .open = queue,
        };
        const space = &app.shell.workspace;
        space.markdown_resources = if (space.masked or space.linked_preview or space.edit_private)
            null
        else
            resources;
        if (app.shell.conversation) |chat| chat.markdown_resources = resources;
    }

    fn lookup(ctx: *anyopaque, base: ?[]const u8, dest: []const u8) ?ui.Image {
        const self: *State = @ptrCast(@alignCast(ctx));
        return self.images.lookup(base, dest);
    }

    fn queue(ctx: *anyopaque, base: ?[]const u8, dest: []const u8) void {
        const self: *State = @ptrCast(@alignCast(ctx));
        self.target = self.parse(base, dest);
    }

    fn parse(self: *State, base: ?[]const u8, dest: []const u8) Target {
        if (dest.len == 0 or dest.len > self.storage.len) return .invalid;
        if (web.safeWeb(dest)) {
            @memcpy(self.storage[0..dest.len], dest);
            return .{ .web = dest.len };
        }
        if (dest[0] == '#') {
            const file = base orelse return .invalid;
            const line = paths.lineNumber(dest[1..]) orelse return .invalid;
            if (file.len > self.storage.len) return .invalid;
            @memcpy(self.storage[0..file.len], file);
            return .{ .file = .{ .len = file.len, .line = line } };
        }
        const path = paths.resolve(&self.storage, base, dest) orelse return .invalid;
        const hash = std.mem.indexOfScalar(u8, dest, '#') orelse
            return .{ .file = .{ .len = path.len } };
        const fragment = dest[hash + 1 ..];
        if (paths.lineNumber(fragment)) |line|
            return .{ .file = .{ .len = path.len, .line = line } };
        return .{ .file = .{
            .len = path.len,
            .anchor = shell.Markdown.anchor(fragment) orelse return .invalid,
        } };
    }

    pub fn afterFrame(self: *State, app: *Workbench) void {
        self.images.afterFrame(app);
        const target = self.target orelse return;
        self.target = null;
        app.shell.path_notice = null;
        self.dispatch(app, target) catch {
            app.shell.path_notice = .open_location_failed;
        };
        app.window.waker().wake();
    }

    fn dispatch(self: *State, app: *Workbench, target: Target) !void {
        const file = switch (target) {
            .web => |len| return web.open(app.allocator, self.storage[0..len]),
            .file => |value| value,
            .invalid => return error.InvalidLink,
        };
        const root = trust.executionRoot(app) orelse return error.Restricted;
        if (!trust.validateExecutionRoot(app)) return error.Restricted;
        const path = self.storage[0..file.len];
        // Honor the project's exclusions and privacy policy before requesting a preview.
        var model = try project.Model.init(app.allocator, app.io, root, .{});
        defer model.deinit();
        if (model.resolver.root_inode != app.workspace_trust.inode) return error.WorkspaceChanged;
        try model.configure(.{
            .protected = app.config.general.private_files,
            .exclusions = app.config.editor.get(.file_scan_exclusions, null).?.names,
        });
        if (model.excluded(path) or model.protected(path)) return error.Restricted;
        if (file.line) |line| if (app.selected) |selected| {
            if (app.shell.workspace.preview == .lines and std.mem.eql(u8, selected, path)) {
                app.shell.revealWorkspace();
                app.shell.workspace.jumpToWithCenter(line, 0, true);
                return;
            }
        };
        app.openPreview(path, null);
        const space = &app.shell.workspace;
        if (!std.mem.eql(u8, app.selected orelse return error.NoSelection, path))
            return error.NoSelection;
        if (file.line) |line| {
            if (space.preview == .loading) {
                app.preview_position = .{ .line = line, .column = 0, .center = true };
            } else if (space.preview == .lines) space.jumpToWithCenter(line, 0, true);
        } else if (file.anchor) |hash| {
            space.show_source = false;
            space.markdown_jump.target = hash;
        }
    }
};

test {
    _ = @import("markdown_host_test.zig");
}

test "Markdown links distinguish explicit web URLs, files, headings and rejected schemes" {
    const t = std.testing;
    var state: State = .{};
    try t.expect(state.parse(null, "https://example.org/guide?q=1") == .web);
    try t.expect(state.parse(null, "file:///C:/app.exe") == .invalid);
    try t.expect(state.parse(null, "https://foo@invalid.test") == .invalid);
    try t.expect(state.parse(null, "javascript:alert(1)") == .invalid);
    const doc = state.parse("docs/README.md", "../index.md#Quick%20Start").file;
    try t.expectEqualStrings("index.md", state.storage[0..doc.len]);
    try t.expectEqual(shell.Markdown.anchor("quick-start"), doc.anchor);
    try t.expectEqual(@as(usize, 7), state.parse(null, "src/main.zig#L8").file.line.?);
}
