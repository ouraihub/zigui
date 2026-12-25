//! Host-side definition navigation. Never project unvalidated server paths or stale offsets.
const std = @import("std");
const project = @import("autocode_project");
const Workspace = @import("autocode_shell").Workspace;
const Workbench = @import("../../workbench.zig").Workbench;
const transport = @import("../../lsp/client/controller.zig");
const Controller = transport.Controller;
const points = @import("definition_position.zig");
const privacy = @import("../workspace/workspace_private.zig");
const trust = @import("../workspace/workspace_trust.zig");
const samePath = @import("workspace_recovery.zig").samePath;
const protocol = @import("../../lsp/protocol/protocol.zig");

pub const Fallback = enum { none, find_all_references };
pub const Pending = struct {
    point: @import("autocode_language_contract").State.Position,
    hash: project.editor_file.Digest,
    draft: bool,
};

pub fn invalidate(app: *Workbench, ctx: Controller.Context) void {
    const space = &app.shell.workspace;
    const results = if (space.definition_results) |*value| value else return;
    if (!results.open or !ctx.allowed or ctx.generation != results.generation) {
        space.clearDefinitionResults();
        return;
    }
    for (results.rows) |row| if (privacy.private(app.config.general, row.path)) {
        space.clearDefinitionResults();
        return;
    };
}

fn openRoot(app: *const Workbench, gpa: std.mem.Allocator) !project.Model {
    const root = trust.executionRoot(app) orelse return error.InvalidRoot;
    var model = try project.Model.init(gpa, app.io, root, .{});
    errdefer model.deinit();
    if ((try model.root.stat(app.io)).inode != app.workspace_trust.inode) return error.InvalidRoot;
    return model;
}

fn sourceMatchesDisk(app: *Workbench, model: *project.Model) bool {
    const path = app.selected orelse return false;
    if (privacy.private(app.config.general, path)) return false;
    const expected = app.bytes orelse return false;
    const bytes = model.readPreview(path, project.editor_file.max_bytes) catch return false;
    defer app.allocator.free(bytes);
    return std.mem.eql(u8, expected, bytes);
}

pub fn sourceCurrent(app: *Workbench, ctx: Controller.Context) bool {
    if (!ctx.allowed or ctx.text == null) return false;
    if (ctx.revision != null) return app.selected != null and !privacy.private(app.config.general, app.selected.?);
    var model = openRoot(app, app.allocator) catch return false;
    defer model.deinit();
    return sourceMatchesDisk(app, &model);
}

pub fn collect(app: *Workbench, generation: u64, navigation: transport.Navigation) void {
    const space = &app.shell.workspace;
    space.clearDefinitionResults();
    collectResults(app, generation, navigation) catch {
        space.lsp.notice = .failed;
    };
}

fn collectResults(app: *Workbench, generation: u64, navigation: transport.Navigation) !void {
    const space = &app.shell.workspace;
    var arena = std.heap.ArenaAllocator.init(app.allocator);
    var transferred = false;
    defer if (!transferred) arena.deinit();
    const a = arena.allocator();
    var model = openRoot(app, app.allocator) catch {
        space.lsp.notice = .outside;
        return;
    };
    defer model.deinit();
    if (space.edit == null and !sourceMatchesDisk(app, &model)) {
        space.lsp.notice = .changed;
        return;
    }
    const mode = app.config.editor.choice(Workspace.DefinitionMode, .lsp_results_location, null);
    var rows: std.ArrayList(Workspace.DefinitionRow) = .empty;
    // ponytail: at most 128 bounded reads per navigation, one per consecutive file;
    // move this to the preview worker if results across many files cause UI stalls.
    var previous: []const u8 = "";
    var disk: ?[]u8 = null;
    var hash: ?project.editor_file.Digest = null;
    defer if (disk) |bytes| app.allocator.free(bytes);
    for (navigation.targets) |target| {
        if (privacy.private(app.config.general, target.path)) continue;
        if (!samePath(previous, target.path)) {
            if (disk) |bytes| app.allocator.free(bytes);
            disk = model.readPreview(target.path, project.editor_file.max_bytes) catch null;
            previous = target.path;
            hash = null;
        }
        const file = disk orelse continue;
        const current = samePath(app.selected orelse "", target.path);
        const draft = if (current and !space.edit_read_only) space.edit else null;
        const text = if (draft) |value| value.text() else withoutBom(file);
        if (current and draft == null and (app.bytes == null or !std.mem.eql(u8, file, app.bytes.?))) continue;
        const line = points.lineAt(text, target.point.line) orelse continue;
        _ = points.byteAt(line.text, target.point.character) orelse continue;
        if (hash == null) hash = project.editor_file.digest(text);
        var row: Workspace.DefinitionRow = .{
            .path = try a.dupe(u8, target.path),
            .point = target.point,
            .hash = hash.?,
            .draft = draft != null,
        };
        if (mode == .multi_buffer and navigation.targets.len > 1) try copyExcerpt(a, text, &row);
        try rows.append(a, row);
    }
    if (rows.items.len == 0) {
        space.lsp.notice = .outside;
        return;
    }
    if (rows.items.len == 1) return jump(app, rows.items[0], .code_navigation);
    if (mode == .multi_buffer) if (app.selected) |path| {
        app.shell.center.tabs.leaveForNavigation(&app.config.editor, path);
    };
    space.definition_results = .{
        .arena = arena,
        .mode = mode,
        .generation = generation,
        .references = navigation.references,
        .rows = rows.items,
        .preview = app.config.editor.flag(.preview_tabs_enabled, null) and
            app.config.editor.flag(.preview_tabs_enable_preview_multibuffer_from_code_navigation, null),
    };
    transferred = true;
    app.shell.center.zoomed = false;
    app.shell.revealWorkspace();
}

pub fn pick(app: *Workbench, ctx: Controller.Context) void {
    const generation = ctx.generation;
    const space = &app.shell.workspace;
    const results = if (space.definition_results) |*value| value else return;
    const index = results.picked orelse return;
    if (results.generation != generation) {
        space.lsp.notice = .changed;
    } else if (sourceCurrent(app, ctx)) {
        jump(app, results.rows[index], if (results.mode == .multi_buffer) .excerpt else .code_navigation);
    } else space.lsp.notice = .changed;
    space.clearDefinitionResults();
    app.window.waker().wake();
}

pub fn openPinned(app: *Workbench, path: []const u8, hash: project.editor_file.Digest, point: @import("autocode_language_contract").State.Position) void {
    jump(app, .{ .path = path, .point = point, .hash = hash, .draft = true }, .tab);
    app.window.waker().wake();
}

fn jump(app: *Workbench, row: Workspace.DefinitionRow, source: @import("autocode_shell").PreviewSource) void {
    const space = &app.shell.workspace;
    if (privacy.private(app.config.general, row.path) or !trust.executionAllowed(app)) {
        space.lsp.notice = .outside;
        return;
    }
    var model = openRoot(app, app.allocator) catch {
        space.lsp.notice = .outside;
        return;
    };
    defer model.deinit();
    const disk = model.readPreview(row.path, project.editor_file.max_bytes) catch {
        space.lsp.notice = .outside;
        return;
    };
    defer app.allocator.free(disk);
    if (!row.draft and !std.mem.eql(u8, &project.editor_file.digest(withoutBom(disk)), &row.hash)) {
        space.lsp.notice = .changed;
        return;
    }
    const target: Pending = .{ .point = row.point, .hash = row.hash, .draft = row.draft };
    if (app.selected != null and samePath(app.selected.?, row.path) and app.bytes != null and
        (row.draft or std.mem.eql(u8, app.bytes.?, disk)))
    {
        app.shell.center.zoomed = false;
        app.shell.revealWorkspace();
        apply(app, target);
        return;
    }
    app.shell.center.zoomed = false;
    @import("workspace_preview.zig").openPreviewFrom(app, row.path, target, source);
}
pub fn apply(app: *Workbench, target: Pending) void {
    const space = &app.shell.workspace;
    const path = app.selected orelse return;
    if (space.edit_private or space.masked or privacy.private(app.config.general, path) or
        !trust.executionAllowed(app))
    {
        space.lsp.notice = .outside;
        return;
    }
    // A server only sees the currently selected draft. Don't jump to a disk
    // coordinate in another file's live draft unless its contents still match.
    const text = if (space.edit) |edit| edit.text() else withoutBom(app.bytes orelse return);
    if (!matchesTarget(app, target, text)) {
        space.lsp.notice = .changed;
        return;
    }
    const row = points.lineAt(text, target.point.line) orelse return;
    const byte = points.byteAt(row.text, target.point.character) orelse return;
    space.lsp.notice = null;
    if (space.edit != null) {
        space.compare_draft = false;
        space.definition_jump = row.offset + byte;
    } else {
        space.markSource(target.point.line, byte, byte);
        if (space.navigation) |*mark| {
            mark.reveal = false;
        } else {
            space.lsp.notice = .outside;
            return;
        }
        space.lsp.reveal = target.point.line;
    }
}

fn matchesTarget(app: *Workbench, target: Pending, text: []const u8) bool {
    if (target.draft) return app.shell.workspace.edit != null and
        std.mem.eql(u8, &project.editor_file.digest(text), &target.hash);
    const disk = app.bytes orelse return false;
    if (!std.mem.eql(u8, &project.editor_file.digest(withoutBom(disk)), &target.hash)) return false;
    if (app.shell.workspace.edit == null or std.mem.eql(u8, text, withoutBom(disk))) return true;
    const normalized = @import("workspace_editor_buffer.zig").normalize(app.allocator, disk) catch return false;
    defer app.allocator.free(normalized.text);
    return std.mem.eql(u8, text, normalized.text);
}

fn copyExcerpt(a: std.mem.Allocator, text: []const u8, row: *Workspace.DefinitionRow) !void {
    const target: usize = row.point.line;
    const radius = Workspace.definition_max_radius;
    row.first_line = target -| radius;
    const last = target + radius;
    const lines = try a.alloc([]const u8, last - row.first_line + 1);
    var iter: points.Lines = .{ .remaining = text };
    var index: usize = 0;
    var count: usize = 0;
    while (index <= last) : (index += 1) {
        const line = iter.next() orelse break;
        if (index < row.first_line) continue;
        lines[count] = try a.dupe(u8, protocol.textPrefix(line.text, Workspace.definition_max_line_bytes));
        count += 1;
    }
    row.lines = lines[0..count];
}

fn withoutBom(bytes: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes;
}

test "definition fallback follows the configured choice" {
    const t = std.testing;
    const prefs = @import("autocode_settings_contract").editor;
    var settings: prefs.Settings = .{};
    try t.expectEqual(Fallback.find_all_references, settings.choice(Fallback, .go_to_definition_fallback, null));
    settings.global[@backingInt(prefs.Id.go_to_definition_fallback)] = .{ .choice = 0 };
    try t.expectEqual(Fallback.none, settings.choice(Fallback, .go_to_definition_fallback, null));
}
