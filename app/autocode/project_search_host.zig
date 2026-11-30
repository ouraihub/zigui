//! UI-thread handoff for asynchronous project search and result navigation.
const project = @import("autocode_project");
const Workbench = @import("workbench.zig").Workbench;
const editor = @import("workspace_editor.zig");

/// Takes ownership only of a result for the current query and workspace.
pub fn receive(
    app: *Workbench,
    result: *?project.Error!project.SearchResult,
    generation: u64,
) void {
    const picker = &app.shell.navigation;
    if (!picker.open or picker.mode != .project or picker.search != .running or
        !app.search_generation.isCurrent(generation) or
        picker.search_revision != picker.query.?.revision) return;
    if (result.*) |value| {
        if (value) |hits| {
            var visible = hits;
            if (app.config.general.redact_private_values) {
                const filtered = visible.arena.allocator().alloc(project.SearchResult.Hit, hits.hits.len) catch {
                    picker.search = .failed;
                    return;
                };
                var count: usize = 0;
                for (hits.hits) |hit| {
                    if (editor.protected(app, hit.path)) continue;
                    filtered[count] = hit;
                    count += 1;
                }
                visible.hits = filtered[0..count];
            }
            picker.search = .{ .result = visible };
            result.* = null;
        } else |_| {
            picker.search = .failed;
            app.log.warn("app.project_search.failed", .{});
        }
    }
}

/// Consumes UI intents after the frame, keeping file I/O on the workspace worker.
pub fn handle(app: *Workbench) void {
    const picker = &app.shell.navigation;
    const worker = app.worker orelse return;
    if (picker.picked_hit) |hit| {
        picker.picked_hit = null;
        if (editor.protected(app, hit.path)) return;
        app.openPreview(hit.path, null);
        if (app.shell.workspace.preview == .loading) app.preview_position = .{
            .line = hit.line,
            .column = 0,
        };
    }
    if (!picker.open or picker.mode != .project or
        picker.search_revision != picker.query.?.revision)
    {
        if (picker.search == .running) {
            worker.cancelSearch();
            _ = app.search_generation.next();
        }
        if (picker.search != .idle) {
            picker.clearSearch();
            app.window.waker().wake();
        }
    }
    if (!picker.submit_search) return;
    picker.submit_search = false;
    if (!picker.open or picker.mode != .project) return;
    const query = &picker.query.?;
    picker.clearSearch();
    picker.search_revision = query.revision;
    const generation = app.search_generation.next();
    const prefs = &app.config.editor;
    const count: usize = @intFromFloat(prefs.number(.excerpt_context_lines, null) + prefs.number(.expand_excerpt_lines, null));
    if (worker.search(query.text(), generation, .{ .context_lines = count })) {
        picker.search = .running;
    } else |_| {
        worker.cancelSearch();
        picker.search = .failed;
        app.log.warn("app.project_search.start_failed", .{});
    }
    app.window.waker().wake();
}
