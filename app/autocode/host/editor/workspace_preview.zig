//! Preview selection, ownership of decoded resources and projection into the editor.
const std = @import("std");
const ui = @import("zigui_ui");
const base = @import("zigui_base");
const markdown = @import("zigui_markdown");
const editor = @import("workspace_editor.zig");
const file_view = @import("file_view_state.zig");
const definitions = @import("workspace_definition.zig");
const definition_position = @import("definition_position.zig");
const StartupTiming = @import("../../startup/startup_timing.zig").Timing;
const Workbench = @import("../../workbench.zig").Workbench;
const Update = @import("autocode_project").WorkerUpdate;

/// Consume a current preview. Only accepted text transfers its bytes out of the update.
pub fn receive(self: *Workbench, update: *Update) void {
    const space = &self.shell.workspace;
    if (update.preview) |preview| {
        if (!self.generation.isCurrent(update.generation) or space.selection == null) return;
        if (preview == .bytes and space.preview == .lines and self.bytes != null and update.preview_linked == space.linked_preview and
            std.mem.eql(u8, preview.bytes, self.bytes.?)) return;
        if (preview == .failure and preview.failure == error.FileNotFound and
            space.preview != .loading and self.config.editor.flag(.close_on_file_delete, null) and !editor.hasUnsavedSelection(self))
        {
            self.language.deselect(&space.lsp);
            self.definition_target = null;
            self.preview_position = null;
            _ = self.document_generation.next();
            self.shell.center.closeDeleted(&self.shell, self.allocator);
            if (self.selected) |path| self.allocator.free(path);
            self.selected = null;
            space.selection = null;
            clearPreview(self);
            space.preview = .none;
            editor.selected(self);
            return;
        }
        _ = self.document_generation.next();
        clearPreview(self);
        space.linked_preview = update.preview_linked;
        space.crlf = preview == .bytes and std.mem.indexOf(u8, preview.bytes, "\r\n") != null;
        const position = self.preview_position;
        self.preview_position = null;
        switch (preview) {
            .failure => |err| {
                self.language.deselect(&space.lsp);
                if (self.definition_target != null) space.lsp.notice = .outside;
                self.definition_target = null;
                space.preview = switch (err) {
                    error.InvalidUtf8 => .invalid,
                    error.TooLarge => .oversized,
                    else => .failed,
                };
            },
            .binary => |bytes| {
                self.definition_target = null;
                if (space.masked) {
                    space.preview = .none;
                    return;
                }
                const decoded = ui.png.decode(self.allocator, bytes) catch |err| {
                    space.preview = switch (err) {
                        error.TooLarge => .oversized,
                        else => .failed,
                    };
                    return;
                };
                self.image = decoded;
                space.preview = .{ .image = .{
                    .image = .{ .w = decoded.w, .h = decoded.h, .pixels = decoded.data },
                    .file_bytes = bytes.len,
                } };
            },
            .bytes => |bytes| {
                const lines = lines: {
                    const sample = StartupTiming.measureDocument(self.startup_timing, update.generation, .index);
                    defer sample.end();
                    break :lines indexLines(self.allocator, bytes);
                } catch {
                    space.preview = .failed;
                    self.language.deselect(&space.lsp);
                    self.definition_target = null;
                    return;
                };
                self.bytes = bytes;
                self.lines = lines;
                update.preview = null;
                space.preview = .{ .lines = lines };
                {
                    const sample = StartupTiming.measureDocument(self.startup_timing, update.generation, .highlight);
                    defer sample.end();
                    refreshHighlights(self);
                }
                if (self.selected) |path| if (!editor.protected(self, path)) {
                    const ext = std.Io.Dir.path.extension(path);
                    if (std.ascii.eqlIgnoreCase(ext, ".md") or
                        std.ascii.eqlIgnoreCase(ext, ".markdown"))
                    {
                        self.markdown_doc = markdown.Document.init(self.allocator);
                        if (self.markdown_doc.?.replace(withoutBom(bytes))) {
                            space.markdown_doc = &self.markdown_doc.?;
                        } else |_| {
                            self.markdown_doc.?.deinit();
                            self.markdown_doc = null;
                            self.log.warn("app.workspace.markdown_unavailable", .{});
                        }
                    }
                };
                {
                    const sample = StartupTiming.measureDocument(self.startup_timing, update.generation, .editor);
                    defer sample.end();
                    editor.openSelected(self);
                }
                self.draft_syntax.update(self);
                if (position) |point| {
                    space.jumpToWithCenter(point.line, point.column, point.center);
                } else if (self.definition_target == null) file_view.restore(self);
            },
        }
    }
}

/// Queue a selection or reveal an already open document.
pub fn openPreviewFrom(self: *Workbench, requested: []const u8, target: ?definitions.Pending, source: @import("autocode_shell").PreviewSource) void {
    const space = &self.shell.workspace;
    const worker = self.worker orelse return;
    space.markdown_jump = .{};
    const sample = StartupTiming.measure(self.startup_timing, .preview_request);
    defer sample.end();
    file_view.remember(self);
    if (target == null) {
        space.clearDefinitionResults();
        self.definition_target = null;
    }
    if (target == null and self.config.general.reveal_if_open and space.preview == .lines and
        self.selected != null and std.mem.eql(u8, self.selected.?, requested))
    {
        self.shell.center.openDocument(&self.shell, self.allocator, requested, source);
        if (space.lsp.status == .failed) self.language.reset(&space.lsp, self.allocator);
        if (!self.shell.workspace_open) {
            space.view_epoch +%= 1;
            space.view_revision = null;
            file_view.restore(self);
        }
        self.shell.center.zoomed = false;
        self.shell.revealWorkspace();
        self.window.waker().wake();
        return;
    }
    space.clearNavigation();
    self.preview_position = null;
    self.shell.path_notice = null;
    const path = self.allocator.dupe(u8, requested) catch {
        space.preview = .failed;
        self.log.err("app.workspace.select_failed", .{ .code = base.Code.out_of_memory });
        self.window.waker().wake();
        return;
    };
    self.shell.center.openDocument(&self.shell, self.allocator, path, source);
    const generation = self.generation.next();
    self.language.deselect(&space.lsp);
    self.definition_target = target;
    // Layout nodes can retain the selected path between frames. The document heading
    // takes a frame-owned copy, while preview bytes remain owned until the next build.
    if (self.selected) |old| self.allocator.free(old);
    self.selected = path;
    clearHighlights(self);
    space.selection = path;
    // Never resolve resources or a pending fragment against the previous document.
    space.markdown_doc = null;
    space.outline_field_id = null;
    _ = space.autoRevealSelection(self.allocator);
    space.show_source = !self.config.editor.flag(.open_markdown_in_preview, null);
    space.preview = .loading;
    self.shell.revealWorkspace();
    editor.selected(self);
    worker.select(path, generation) catch {
        space.preview = .failed;
        self.definition_target = null;
    };
    self.window.waker().wake();
}

/// Rebuild source spans after the content or language configuration changes.
pub fn refreshHighlights(self: *Workbench) void {
    clearHighlights(self);
    const space = &self.shell.workspace;
    if (space.preview != .lines) return;
    const bytes = withoutBom(self.bytes orelse return);
    const path = self.selected orelse return;
    if (editor.protected(self, path)) return;
    const entry = self.config.matchLanguage(path) orelse return;
    space.language_name = entry.definition.name;
    const query = entry.query orelse return;
    const spans = query.highlight(self.allocator, self.io, bytes) catch {
        self.log.warn("app.workspace.highlights_unavailable", .{});
        return;
    };
    self.highlights = spans;
    space.source = bytes;
    space.source_spans = spans;
}

fn clearHighlights(self: *Workbench) void {
    const space = &self.shell.workspace;
    self.draft_syntax.clear(self);
    space.language_name = null;
    space.source = "";
    space.source_spans = &.{};
    if (self.highlights) |spans| self.allocator.free(spans);
    self.highlights = null;
}

/// Clears parsed preview resources before replacing the source bytes or the project.
pub fn clearPreview(self: *Workbench) void {
    clearHighlights(self);
    self.shell.workspace.clearNavigation();
    self.shell.workspace.linked_preview = false;
    if (self.git_marks) |marks| self.allocator.free(marks);
    self.git_marks = null;
    self.shell.workspace.git_markers = null;
    self.shell.workspace.clearBlame();
    self.shell.workspace.markdown_doc = null;
    if (self.markdown_doc) |*doc| doc.deinit();
    self.markdown_doc = null;
    if (self.image) |*image| image.deinit(self.allocator);
    if (self.shell.workspace.preview == .image) self.shell.workspace.preview = .none;
    self.image = null;
    if (self.lines) |lines| self.allocator.free(lines);
    if (self.bytes) |bytes| self.allocator.free(bytes);
    self.lines = null;
    self.bytes = null;
}

fn indexLines(allocator: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error![][]const u8 {
    const content = withoutBom(bytes);
    var parts: definition_position.Lines = .{ .remaining = content };
    var count: usize = 0;
    if (content.len != 0) while (parts.next()) |_| {
        count += 1;
    };
    const lines = try allocator.alloc([]const u8, count);
    parts = .{ .remaining = content };
    for (lines) |*line| line.* = parts.next().?.text;
    return lines;
}

/// Borrow text without its optional UTF-8 BOM, as used by the line index and LSP.
pub fn withoutBom(bytes: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes;
}
