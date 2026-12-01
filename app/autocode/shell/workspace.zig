//! Workspace presentation. The host owns every snapshot and preview supplied here.
const std = @import("std");
const ui = @import("zigui_ui");
const project = @import("autocode_project_contract");
const Locale = @import("autocode_i18n").Locale;
const markdown = @import("zigui_markdown");
const document_view = @import("markdown_view.zig");
const settings = @import("autocode_settings_contract");
const Span = settings.HighlightSpan;
const highlights = @import("highlight_preview.zig");
pub const language_service = @import("language_service.zig");
pub const FileIcons = @import("file_icons.zig").Icons;
pub const FileIconsProvider = @import("file_icons.zig").Provider;
const toolbar = @import("toolbar.zig");
pub const ToolbarResult = toolbar.Result;

pub const Workspace = struct {
    pub const Snapshot = struct {
        revision: usize,
        path: usize,
        content: union(enum) {
            preview: struct { rows: usize, count: usize },
            editor: struct { generation: usize, revision: u64 },
        },
    };
    const Target = struct {
        editor_range: ?ui.EditRange = null,
        focus_editor: bool = false,
        center: bool = false,
        snapshot: Snapshot,
        line: usize,
        start: usize,
        end: usize,
        reveal: bool = true,
    };
    const LanguageService = @import("autocode_language_contract").State;
    pub const DefinitionResults = @import("definition_results.zig").Results;
    pub const DefinitionRow = @import("definition_results.zig").Row;
    pub const DefinitionMode = @import("definition_results.zig").Mode;
    pub const definition_max_radius = @import("definition_results.zig").max_radius;
    pub const definition_max_line_bytes = @import("definition_results.zig").max_line_bytes;

    pub const EditAction = enum { save, discard };
    pub const EditNote = enum { saved, discarded, conflict, failed, invalid_edit, private_draft, memory_only, recovered, restricted, limit };

    /// Borrowed only between host hooks. Masked buffers are never passed to textField.
    edit: ?*ui.EditBuffer = null,
    edit_action: ?EditAction = null,
    edit_note: ?EditNote = null,
    edit_enabled: bool = false,
    edit_dirty: bool = false,
    edit_private: bool = false,
    linked_preview: bool = false,
    edit_memory_only: bool = false,
    edit_read_only: bool = false,
    edit_generation: usize = 0,
    compare_draft: bool = false,
    git_markers: ?[]const project.GitMark = null,
    edit_field_id: ui.Id = 0,
    edit_composing: bool = false,
    view_state: ui.TextFieldViewState = .{},
    view_revision: ?u64 = null,
    restore_view: ?ui.TextFieldViewState = null,
    view_epoch: usize = 0,
    autosave_wait: ?u32 = null,
    confirm_discard: bool = false,
    masked: bool = false,
    drafts: []const []const u8 = &.{},
    draft_request: ?[]const u8 = null,

    status: enum { absent, loading, ready, failed } = .absent,
    entries: []const project.Entry = &.{},
    finder_entries: ?[]const project.Entry = null,
    expand_request: ?[]const u8 = null,
    search_seed: project.SearchSeed = .{},
    selection: ?[]const u8 = null,
    open_request: ?[]const u8 = null,
    open_source: @import("document_tabs.zig").Source = .direct,
    crlf: bool = false,
    watch_failed: bool = false,
    preview: union(enum) {
        none,
        loading,
        lines: []const []const u8,
        image: struct { image: ui.Image, file_bytes: usize },
        invalid,
        oversized,
        failed,
    } = .none,
    markdown_doc: ?*const markdown.Document = null,
    /// Borrowed from the current host-owned preview and configuration snapshots.
    language_name: ?[]const u8 = null,
    source: []const u8 = "",
    source_spans: []const Span = &.{},
    draft_spans: []const Span = &.{},
    syntax_wait: ?u32 = null,
    lsp: LanguageService = .{},
    show_source: bool = false,
    navigation_revision: usize = 0,
    navigation: ?Target = null,
    definition_results: ?DefinitionResults = null,
    /// Committed UTF-8 byte offset for a one-shot editable draft jump.
    definition_jump: ?usize = null,
    font_size: f32 = 15,
    editor_appearance: ?settings.EditorAppearance = null,
    editor_settings: settings.editor.Settings = .{},
    system_auto_hide_scrollbars: bool = true,
    buffer_typeface: ?settings.Typeface = null,
    markdown_typeface: ?settings.Typeface = null,
    markdown_code_font: ui.text_system.Font = .{},
    /// Borrows the active theme's immutable syntax colors from the host.
    syntax: settings.SyntaxPalette = .{},
    /// Host-supplied icon theme; built-in glyphs when unset.
    icons: FileIcons = .{},
    // Owns only IDs of collapsed folders. Snapshots can be replaced independently.
    collapsed: std.StringHashMapUnmanaged(void) = .empty,
    visible: std.ArrayList(usize) = .empty,
    // Index into entries, remapped on snapshot replacement while the selection survives.
    tree_reveal: ?struct { index: usize, selection_address: usize } = null,
    toolbar_state: toolbar.State = .{},
    toolbar_result: ToolbarResult = .{},
    dirty: bool = true,

    pub fn deinit(self: *Workspace, allocator: std.mem.Allocator) void {
        self.clearDefinitionResults();
        var keys = self.collapsed.keyIterator();
        while (keys.next()) |key| allocator.free(key.*);
        self.collapsed.deinit(allocator);
        self.visible.deinit(allocator);
        self.* = undefined;
    }

    /// Releases project-specific state while retaining display settings and icon provider.
    pub fn clearProject(self: *Workspace, allocator: std.mem.Allocator) void {
        const font_size = self.font_size;
        const editor_appearance = self.editor_appearance;
        const editor_settings = self.editor_settings;
        const auto_hide_scrollbars = self.system_auto_hide_scrollbars;
        const buffer_typeface = self.buffer_typeface;
        const markdown_typeface = self.markdown_typeface;
        const markdown_code_font = self.markdown_code_font;
        const icons = self.icons;
        const syntax = self.syntax;
        const navigation_revision = self.navigation_revision +% 1;
        self.deinit(allocator);
        self.* = .{
            .font_size = font_size,
            .editor_appearance = editor_appearance,
            .editor_settings = editor_settings,
            .system_auto_hide_scrollbars = auto_hide_scrollbars,
            .buffer_typeface = buffer_typeface,
            .markdown_typeface = markdown_typeface,
            .markdown_code_font = markdown_code_font,
            .icons = icons,
            .syntax = syntax,
            .navigation_revision = navigation_revision,
        };
    }

    pub fn setEntries(self: *Workspace, entries: []const project.Entry) void {
        self.entries = entries;
        self.dirty = true;
        if (self.tree_reveal != null) {
            if (self.revealPath()) |path| {
                if (self.fileIndex(path)) |index| {
                    self.tree_reveal.?.index = index;
                    return;
                }
            }
            self.tree_reveal = null;
        }
    }

    fn fileIndex(self: *const Workspace, path: []const u8) ?usize {
        for (self.entries, 0..) |entry, index| {
            if (entry.kind == .file and entry.depth != 0 and std.mem.eql(u8, entry.id, path)) return index;
        }
        return null;
    }

    fn selectedFileIndex(self: *const Workspace) ?usize {
        if (self.status != .ready) return null;
        return self.fileIndex(self.selection orelse return null);
    }

    fn revealPath(self: *const Workspace) ?[]const u8 {
        const pending = self.tree_reveal orelse return null;
        const path = self.selection orelse return null;
        return if (@intFromPtr(path.ptr) == pending.selection_address) path else null;
    }

    pub fn canRevealSelection(self: *const Workspace) bool {
        return self.selectedFileIndex() != null;
    }

    pub fn revealSelection(self: *Workspace, gpa: std.mem.Allocator) bool {
        const index = self.selectedFileIndex() orelse return false;
        var parent = self.entries[index].parent;
        while (parent) |p| {
            const dir = self.entries[p];
            if (self.collapsed.fetchRemove(dir.id)) |old| {
                gpa.free(old.key);
                self.dirty = true;
            }
            parent = dir.parent;
        }
        self.tree_reveal = .{ .index = index, .selection_address = @intFromPtr(self.selection.?.ptr) };
        return true;
    }

    fn buildVisible(self: *Workspace, allocator: std.mem.Allocator) void {
        if (!self.dirty) return;
        self.visible.clearRetainingCapacity();
        self.visible.ensureTotalCapacity(allocator, self.entries.len) catch
            @panic("workspace tree: out of memory");
        var hidden_below: ?u16 = null;
        for (self.entries, 0..) |entry, index| {
            if (entry.depth == 0) continue;
            if (hidden_below) |depth| {
                if (entry.depth > depth) continue;
                hidden_below = null;
            }
            self.visible.appendAssumeCapacity(index);
            if (entry.lazy or self.collapsed.contains(entry.id)) hidden_below = entry.depth;
        }
        self.dirty = false;
    }

    pub fn tree(self: *Workspace, c: *ui.Context, lang: Locale, height: f32) void {
        const opts: ui.TextOptions = .{ .color = c.theme.muted, .wrap = true };
        switch (self.status) {
            .absent => return ui.text(c, lang.text(.no_project), opts),
            .loading => return ui.text(c, lang.text(.loading), opts),
            .failed => return ui.text(c, lang.text(.scan_failed), opts),
            .ready => {},
        }
        if (self.tree_reveal) |pending| {
            const path = self.revealPath();
            if (path == null or !std.mem.eql(u8, path.?, self.entries[pending.index].id)) self.tree_reveal = null;
        }
        self.buildVisible(c.gpa);
        if (self.visible.items.len == 0) return ui.text(c, lang.text(.empty_tree), opts);
        const m = c.theme.controls;
        const row_h = @max(1.4 * c.theme.font_size, m.icon_size + 2 * m.inset);
        const reveal = if (self.tree_reveal) |pending| std.mem.indexOfScalar(usize, self.visible.items, pending.index) else null;
        const list = ui.virtualListReveal(c, "workspace-tree", self.visible.items.len, row_h, height, reveal);
        defer list.end();
        for (self.visible.items[list.first..list.stop], list.first..) |index, visible_index| {
            const entry = self.entries[index];
            const folder = entry.kind == .directory;
            const closed = folder and (entry.lazy or self.collapsed.contains(entry.id));
            var unsaved = false;
            if (!folder) for (self.drafts) |draft| {
                if (std.mem.eql(u8, draft, entry.id)) {
                    unsaved = true;
                    break;
                }
            };
            const selected = if (self.selection) |path| std.mem.eql(u8, path, entry.id) else false;
            c.key(entry.id);
            const row = ui.div(c).row().wFull().h(row_h).shrink(0)
                .px(m.inset).gap(m.inset).itemsCenter().clip();
            defer row.end();
            const it = row.interact(.{ .name = entry.id, .cursor = .hand });
            if (reveal == visible_index) {
                c.setFocus(it.id);
                self.tree_reveal = null;
            }
            c.node(row.index).semantic = .{ .button = .{ .selected = if (folder) null else selected } };
            if (it.pressed or selected) {
                _ = row.bg(c.theme.tab_selected_background orelse c.theme.surface_pressed);
            } else if (it.hovered) _ = row.bg(c.theme.surface_hover);
            if (c.focus == it.id) _ = row.border(c.theme.focus, m.stroke);
            const indent = @as(f32, @floatFromInt(@min(entry.depth - 1, 8))) * m.gap;
            if (indent > 0) ui.div(c).w(indent).shrink(0).end();
            if (folder) {
                self.icons.chevron(c, !closed);
            } else ui.div(c).w(m.icon_size).shrink(0).end();
            if (folder) self.icons.folder(c, entry.name, !closed) else self.icons.file(c, entry.name);
            if (unsaved) ui.textf(c, .{ .truncate = true }, "{s} •", .{entry.name}) else ui.text(c, entry.name, .{ .truncate = true });
            if (!it.clicked) continue;
            if (folder) {
                if (entry.lazy) {
                    self.expand_request = entry.id;
                    continue;
                }
                if (self.collapsed.fetchRemove(entry.id)) |old| {
                    c.gpa.free(old.key);
                } else {
                    const key = c.gpa.dupe(u8, entry.id) catch @panic("workspace tree: out of memory");
                    self.collapsed.put(c.gpa, key, {}) catch @panic("workspace tree: out of memory");
                }
                self.dirty = true;
            } else {
                self.open_request = entry.id;
                self.open_source = if (c.input.double_click) .direct else .project_panel;
            }
        }
    }

    /// Borrowed rows over the host-bounded text; search needs no copies or line index.
    pub const DocumentLines = union(enum) {
        preview: []const []const u8,
        editor: std.mem.SplitIterator(u8, .scalar),

        pub fn next(rows: *DocumentLines) ?[]const u8 {
            switch (rows.*) {
                .preview => |*lines| {
                    if (lines.len == 0) return null;
                    const row = lines.*[0];
                    lines.* = lines.*[1..];
                    return row;
                },
                .editor => |*lines| {
                    const row = lines.next() orelse return null;
                    return if (lines.index != null and std.mem.endsWith(u8, row, "\r")) row[0 .. row.len - 1] else row;
                },
            }
        }
    };

    fn previewLines(self: *const Workspace) ?[]const []const u8 {
        if (self.preview != .lines or self.preview.lines.len == 0) return null;
        return self.preview.lines;
    }

    pub fn documentLines(self: *const Workspace) ?DocumentLines {
        if (self.masked or self.selection == null) return null;
        if (self.edit) |edit| return .{ .editor = std.mem.splitScalar(u8, edit.text(), '\n') };
        return .{ .preview = self.previewLines() orelse return null };
    }

    pub fn documentSnapshot(self: *const Workspace) ?Snapshot {
        if (self.masked) return null;
        const path = self.selection orelse return null;
        return .{
            .revision = self.navigation_revision,
            .path = @intFromPtr(path.ptr),
            .content = if (self.edit) |edit|
                .{ .editor = .{ .generation = self.edit_generation, .revision = edit.revision } }
            else blk: {
                const lines = self.previewLines() orelse return null;
                break :blk .{ .preview = .{ .rows = @intFromPtr(lines.ptr), .count = lines.len } };
            },
        };
    }

    pub fn clearDefinitionResults(self: *Workspace) void {
        if (self.definition_results) |*results| results.arena.deinit();
        self.definition_results = null;
    }

    /// Invalidate before the host releases or replaces the borrowed preview.
    pub fn clearNavigation(self: *Workspace) void {
        self.navigation_revision +%= 1;
        self.navigation = null;
        self.definition_jump = null;
        self.search_seed.len = 0;
        self.restore_view = null;
        self.view_revision = null;
        self.lsp.target = null;
        self.lsp.reveal = null;
    }

    /// Reveal a zero-based line / UTF-8 scalar column, clamped to the document.
    pub fn jumpTo(self: *Workspace, line: usize, column: usize) void {
        self.jumpToWithCenter(line, column, false);
    }

    pub fn jumpToWithCenter(self: *Workspace, line: usize, column: usize, center: bool) void {
        var rows = self.documentLines() orelse return;
        var bytes = rows.next() orelse return;
        var index: usize = 0;
        while (index < line) : (index += 1) bytes = rows.next() orelse break;
        var start: usize = 0;
        var remaining = column;
        while (remaining != 0 and start < bytes.len) : (remaining -= 1) {
            start += @min(bytes.len - start, std.unicode.utf8ByteSequenceLength(bytes[start]) catch 1);
        }
        self.setTarget(index, bytes, start, start, true, center);
    }

    /// Mark byte boundaries in a logical source row, independently of LSP state.
    pub fn markSource(self: *Workspace, line: usize, start: usize, end: usize) void {
        self.markSourceWithCenter(line, start, end, false);
    }

    pub fn markSourceWithCenter(self: *Workspace, line: usize, start: usize, end: usize, center: bool) void {
        var rows = self.documentLines() orelse return;
        for (0..line) |_| _ = rows.next() orelse return;
        self.setTarget(line, rows.next() orelse return, start, end, false, center);
    }

    fn setTarget(self: *Workspace, line: usize, bytes: []const u8, start: usize, end: usize, focus_editor: bool, center: bool) void {
        if (start > end or end > bytes.len or
            (start < bytes.len and bytes[start] & 0xc0 == 0x80) or
            (end < bytes.len and bytes[end] & 0xc0 == 0x80)) return;
        const snapshot = self.documentSnapshot() orelse return;
        self.navigation = .{ .snapshot = snapshot, .line = line, .start = start, .end = end, .focus_editor = focus_editor, .center = center };
        if (self.edit) |edit| {
            const offset = @intFromPtr(bytes.ptr) - @intFromPtr(edit.text().ptr);
            self.navigation.?.editor_range = .{ .start = offset + start, .end = offset + end };
        }
        self.compare_draft = false;
        self.show_source = true;
    }

    pub fn document(self: *Workspace, c: *ui.Context, lang: Locale, height: f32) void {
        if (self.navigation) |target| {
            if (!std.meta.eql(@as(?Snapshot, target.snapshot), self.documentSnapshot())) self.navigation = null;
        }
        const opts: ui.TextOptions = .{ .color = c.theme.muted, .wrap = true };
        if (self.status == .absent) return ui.text(c, lang.text(.no_project), opts);
        if (self.definition_results) |*results| {
            results.update(c, lang, &self.editor_settings, height);
            if (results.mode == .multi_buffer and results.open and results.active) return;
        }
        const selection = self.selection orelse {
            _ = self.draftBar(c, lang);
            return ui.text(c, lang.text(.select_file), opts);
        };
        if (self.edit != null and self.definition_jump != null) {
            self.show_source = true;
            self.compare_draft = false;
        }
        var markdown_height: f32 = 0;
        if (!self.masked and self.markdown_doc != null) {
            const m = c.theme.controls;
            const bar_height = c.theme.font_size * 1.5 + 2 * m.button_pad_y;
            const row = ui.div(c).row().wFull().h(bar_height).gap(m.inset).itemsCenter();
            defer row.end();
            markdown_height = bar_height + m.gap;
            if (ui.tabButton(c, "formatted", lang.text(.markdown_preview), !self.show_source).clicked) {
                self.show_source = false;
                self.compare_draft = false;
            }
            if (ui.tabButton(c, "source", lang.text(.markdown_source), self.show_source).clicked) {
                self.show_source = true;
                self.compare_draft = false;
            }
        }
        const draft_height = self.draftBar(c, lang);
        const prefs = &self.editor_settings;
        const comparing = self.edit != null and self.compare_draft and self.edit_dirty and self.preview == .lines;
        const formatted = self.markdown_doc != null and !self.show_source and !comparing;
        const has_editor = self.edit != null and !self.masked and !formatted and !comparing;
        const toolbar_visible = prefs.flag(.toolbar_breadcrumbs, null) or prefs.flag(.toolbar_quick_actions, null) or
            (has_editor and !self.edit_read_only and prefs.flag(.toolbar_selections_menu, null));
        self.toolbar_result = if (toolbar_visible)
            toolbar.draw(&self.toolbar_state, c, lang, selection, prefs, has_editor, self.edit_read_only, self.canRevealSelection(), self.documentSnapshot() != null)
        else
            .{};
        const toolbar_height = if (toolbar_visible) toolbar.height + c.theme.controls.gap else 0;
        const reserved = markdown_height + draft_height + toolbar_height;
        const line_numbers = self.toolbar_state.line_numbers orelse prefs.flag(.gutter_line_numbers, null);
        if (self.masked) return ui.text(c, translated(lang, "私有文件内容已隐藏。", "Private file content is hidden."), opts);
        if (formatted) {
            document_view.render(c, selection, self.markdown_doc.?, @max(0, height - reserved), .{
                .prose = self.markdown_typeface,
                .code = self.markdown_code_font,
                .max_width = if (prefs.flag(.markdown_limit_width, null)) prefs.number(.markdown_max_width, null) else null,
            });
            return;
        }
        const face = self.buffer_typeface orelse settings.Typeface{ .size = self.font_size };
        const style: ui.text_system.TextStyle = .{ .mono = true, .size = face.size, .font = face.font, .weight = face.weight };
        const row_h = @max(1, face.size * face.line_height);
        if (self.edit) |edit| {
            if (comparing) {
                @import("editor_diff.zig").draw(c, self.preview.lines, edit.text(), &self.editor_settings, self.language_name, height - reserved, face.size);
                return;
            }
            c.key(selection);
            const slot = ui.div(c).wFull();
            defer slot.end();
            c.keyInt(self.view_epoch);
            const view_scope = ui.div(c).wFull();
            defer view_scope.end();
            c.keyInt(self.edit_generation);
            const field = ui.div(c).wFull();
            defer field.end();
            const doc_lsp = @import("editor_document_lsp.zig");
            const linked_lsp = @import("editor_linked.zig");
            const allowed = !self.edit_read_only and !self.edit_private;
            const outline_label = translated(lang, "文档大纲", "Document Outline");
            const outline_height = if (allowed) doc_lsp.outline(c, outline_label, field.id(), edit, prefs, self.language_name, &self.lsp) else 0;
            const viewport_height = @max(0, height - reserved - outline_height);
            var field_options: ui.TextFieldOptions = .{
                .viewport_height = viewport_height,
                .mono = true,
                .font = face.font,
                .font_size = face.size,
                .font_weight = face.weight,
                .line_height = if (self.buffer_typeface) |projected| projected.line_height else null,
                .read_only = self.edit_read_only,
                .borderless = true,
                .padding = 0,
                .background = c.theme.content_background orelse c.theme.background,
            };
            @import("editor_options.zig").project(c.alloc(), &field_options, self.editor_appearance, &self.editor_settings, self.language_name, line_numbers);
            if (field_options.bookmarks_label != null) field_options.bookmarks_label = translated(lang, "书签", "Bookmark");
            if (field_options.folds_label != null) field_options.folds_label = translated(lang, "折叠代码块", "Fold code block");
            if (field_options.viewport.scroll) |*scroll| {
                const E = settings.editor;
                if (self.editor_settings.choice(E.ShowScrollbar, .scrollbar_show, null) == .system and !self.system_auto_hide_scrollbars)
                    scroll.bars = .always;
                scroll.vertical_name = translated(lang, "编辑器垂直滚动条", "Vertical scrollbar");
                scroll.horizontal_name = translated(lang, "编辑器水平滚动条", "Horizontal scrollbar");
                if (self.lsp.status == .ready)
                    scroll.markers = @import("editor_options.zig").diagnostics(c, &self.editor_settings, self.lsp.diagnostic_lines);
                if (self.git_markers) |marks| {
                    if (self.editor_settings.flag(.scrollbar_git_diff, null)) {
                        const projected = c.alloc().alloc(ui.TextFieldOptions.Viewport.Marker, marks.len) catch @panic("git markers");
                        for (projected, marks) |*marker, git_mark| marker.* = .{ .line = git_mark.line, .color = switch (git_mark.kind) {
                            .added => c.theme.accent,
                            .modified => c.theme.focus,
                            .deleted => c.theme.accent_pressed,
                        } };
                        scroll.markers = projected;
                    }
                }
            }
            if (allowed) {
                @import("editor_annotations.zig").options(c, field.id(), edit, prefs, self.language_name, &self.lsp, &field_options);
                doc_lsp.options(c, field.id(), edit, prefs, self.language_name, &self.lsp, &field_options, self.draft_spans, &self.syntax);
                linked_lsp.options(c, field.id(), edit, prefs.flag(.linked_edits, self.language_name), &self.lsp, &field_options);
            }
            if (self.definition_jump) |target| {
                field_options.jump_to = target;
                field_options.jump_alignment = prefs.choice(ui.ListReveal.Alignment, .go_to_definition_scroll_strategy, null);
                self.definition_jump = null;
            }
            if (field_options.jump_to != null) field_options.jump_focus = c.modal_scope == std.math.maxInt(u32);
            const input_composing = c.input.preedit != null or c.input.ime_commit != null;
            if (self.navigation) |*target| if (target.editor_range) |range| {
                field_options.navigation_highlight = range;
                if (target.reveal and !input_composing) {
                    if (field_options.jump_to != null) {
                        c.changed = true;
                    } else {
                        field_options.jump_to = range.start;
                        field_options.jump_alignment = if (target.center) .center else .minimum;
                        field_options.jump_focus = target.focus_editor;
                        target.reveal = false;
                    }
                }
            };
            if (!input_composing and !self.edit_read_only) {
                if (self.restore_view) |*saved| if (field_options.jump_to == null) {
                    field_options.restore_view = saved;
                };
                field_options.capture_view = &self.view_state;
            }
            const reply = ui.textField(c, translated(lang, "文档编辑器", "Document editor"), edit, field_options);
            if (field_options.capture_view != null and !reply.composing) {
                self.restore_view = null;
                self.view_revision = edit.revision;
                if (self.edit_private) self.search_seed.len = 0 else @import("search_seed.zig").capture(&self.search_seed, edit.text(), self.view_state.selection);
            }
            if (allowed) {
                doc_lsp.afterField(c, outline_label, field.id(), reply, edit, prefs, self.language_name, &self.lsp);
                linked_lsp.afterField(c, field.id(), reply, edit, prefs.flag(.linked_edits, self.language_name), &self.lsp);
                if (self.lsp.status == .ready and !reply.changed and !reply.composing) {
                    const offset = if (c.input.released and c.input.ctrl_down) reply.hover_offset else if (reply.id == c.focus and c.input.keyPressed(.f12, .{}))
                        if (reply.selection) |range| range.end else null
                    else
                        null;
                    if (offset) |at| self.lsp.definition = linked_lsp.position(edit.text(), at);
                }
            }
            if (self.toolbar_result.selection) |command| {
                if (ui.selectTextField(c, reply, edit, switch (command) {
                    .all => .all,
                    .line => .line,
                    .clear => .clear,
                })) self.toolbar_result.selection = null;
            }
            self.edit_field_id = reply.id;
            self.edit_composing = reply.composing;
            if (reply.id == c.focus and !reply.composing and !self.edit_read_only) for (c.input.keys()) |event| {
                if (event.key == .s and event.mods == (ui.input.Mods{ .ctrl = true }) and (self.edit_dirty or reply.changed)) self.edit_action = .save;
            };
            if (reply.failure != null and self.edit_note != .invalid_edit) {
                self.edit_note = .invalid_edit;
                c.changed = true;
            }
            if (reply.changed and self.edit_note == .invalid_edit and reply.failure == null) self.edit_note = null;
            if (!self.edit_read_only) {
                var local_service: LanguageService = .{};
                const service = if (self.edit_private) &local_service else &self.lsp;
                const assist = @import("editor_assistance.zig");
                const completion = @import("editor_completion.zig");
                const actions = @import("editor_actions.zig");
                c.key("editor-assistance-state");
                const overlays = ui.div(c);
                defer overlays.end();
                const overlay_state = c.useState(struct { hover: assist.State = .{}, suggestions: completion.State = .{}, actions: actions.State = .{} }, overlays.id());
                const hover = &overlay_state.hover;
                const suggestions = &overlay_state.suggestions;
                completion.draw(suggestions, c, lang, reply, edit, &self.editor_settings, self.language_name, service, self.system_auto_hide_scrollbars);
                if (!self.edit_private) {
                    hover.draw(c, lang, reply, edit, &self.editor_settings, service, if (suggestions.accepted) suggestions.active_caret else null);
                    if (self.editor_settings.flag(.toolbar_code_actions, null))
                        overlay_state.actions.draw(c, lang, reply, edit, service);
                    if (self.editor_settings.choice(settings.editor.CodeLens, .code_lens, null) == .menu)
                        @import("editor_annotations.zig").lensMenu(c, "CodeLens", field.id(), edit.revision, service);
                }
            }
            return;
        }
        switch (self.preview) {
            .none, .loading => ui.text(c, lang.text(.reading), opts),
            .invalid => ui.text(c, lang.text(.invalid_text), opts),
            .oversized => ui.text(c, lang.text(.too_large), opts),
            .failed => ui.text(c, lang.text(.read_failed), opts),
            .image => |preview| @import("image_viewer.zig").draw(c, lang, preview.image, preview.file_bytes, @max(0, height - reserved), self.editor_settings.choice(settings.editor.ImageUnit, .image_viewer_unit, null) == .decimal),
            .lines => |lines| {
                if (lines.len == 0) return ui.text(c, lang.text(.empty_file), opts);
                const viewport = @max(0, height - reserved);
                c.key(selection);
                const slot = ui.div(c).wFull();
                defer slot.end();
                const nav_reveal: ?ui.ListReveal = if (self.navigation) |target| if (target.reveal) .{ .index = target.line, .alignment = if (target.center) .center else .minimum } else null else null;
                const reveal: ?ui.ListReveal = if (self.lsp.reveal) |index| .{
                    .index = index,
                    .alignment = self.editor_settings.choice(ui.ListReveal.Alignment, .go_to_definition_scroll_strategy, null),
                } else nav_reveal;
                const list = ui.virtualListScroll(c, "workspace-preview", lines.len, row_h, viewport, reveal);
                if (list.stop != 0) {
                    if (self.lsp.reveal == null) {
                        if (self.navigation) |*target| target.reveal = false;
                    } else {
                        self.lsp.reveal = null;
                        if (nav_reveal != null) c.changed = true;
                    }
                }
                defer list.end();
                const fade = if (self.editor_appearance) |appearance| std.math.clamp(appearance.unnecessary_code_fade, 0, 1) else 0;
                const ranges = if (fade > 0 and self.lsp.status == .ready and list.first < list.stop)
                    highlights.resolveRanges(c.alloc(), lines, self.lsp.unnecessary)
                else
                    &.{};
                const number_width = if (line_numbers) blk: {
                    var digits: usize = 1;
                    var count = lines.len;
                    while (count >= 10) : (count /= 10) digits += 1;
                    const minimum: usize = @intFromFloat(prefs.number(.gutter_min_line_number_digits, null));
                    break :blk c.text.width("0", style) * @as(f32, @floatFromInt(@max(digits, minimum) + 2));
                } else 0;
                for (list.first..list.stop) |index| {
                    c.keyInt(index);
                    const row = ui.div(c).row().wFull().h(row_h).shrink(0).clip();
                    defer row.end();
                    if (number_width > 0) {
                        const gutter = ui.div(c).w(number_width).hFull().row().itemsCenter().justifyEnd().px(c.theme.controls.gap).shrink(0).clip();
                        ui.textf(c, .{ .mono = true, .size = style.size, .font = style.font, .weight = style.weight, .color = c.theme.muted }, "{d}", .{index + 1});
                        gutter.end();
                    }
                    const source_row = ui.div(c).hFull().w(0).grow(1).clip();
                    defer source_row.end();
                    const line = lines[index];
                    language_service.sourceRow(&self.lsp, c, source_row, line, index, style);
                    const faded = if (line.len <= highlights.max_line_bytes)
                        highlights.fadedRow(c.alloc(), line.len, index, ranges)
                    else
                        &.{};
                    const offset = @intFromPtr(line.ptr) -| @intFromPtr(self.source.ptr);
                    const has_source = offset <= self.source.len and line.len <= self.source.len - offset and
                        @intFromPtr(line.ptr) >= @intFromPtr(self.source.ptr);
                    const colored = highlights.draw(c, &self.syntax, line, offset, if (has_source) self.source_spans else &.{}, style, row_h, faded, fade, self.buffer_typeface == null);
                    if (colored) {
                        c.node(source_row.index).name = line;
                        c.node(source_row.index).semantic = .text;
                    } else ui.text(c, line, .{ .mono = true, .size = style.size, .font = style.font, .weight = style.weight, .truncate = true });
                    if (self.navigation) |target| if (target.line == index) {
                        _ = row.bg(c.theme.tab_selected_background orelse c.theme.surface_pressed);
                        const x = c.text.width(line[0..target.start], style);
                        const width = @max(2, c.text.width(line[target.start..target.end], style));
                        ui.div(c).absolute(x, row_h - 2).size(width, 2).bg(c.theme.focus).end();
                    };
                }
            },
        }
    }
    fn draftBar(self: *Workspace, c: *ui.Context, lang: Locale) f32 {
        const m = c.theme.controls;
        const row_height = c.theme.font_size * 1.5 + 2 * m.button_pad_y;
        var rows: f32 = 0;
        if (self.edit != null and self.edit_dirty) {
            const row = ui.div(c).row().wFull().h(row_height).gap(m.inset).itemsCenter();
            defer row.end();
            rows += 1;
            const save_label = if (self.masked) translated(lang, "保存隐藏的修改", "Save hidden changes") else translated(lang, "保存", "Save");
            if (ui.button(c, save_label, .{ .key = "save-document", .disabled = self.edit_read_only }).clicked) self.edit_action = .save;
            if (!self.masked and self.preview == .lines and ui.button(c, if (self.compare_draft) translated(lang, "返回编辑", "Back to editor") else translated(lang, "与磁盘比较", "Compare with disk"), .{ .key = "compare-draft" }).clicked) {
                self.compare_draft = !self.compare_draft;
                self.show_source = true;
            }
            if (ui.button(c, if (self.confirm_discard)
                translated(lang, "确认放弃修改", "Confirm discard changes")
            else
                translated(lang, "放弃修改…", "Discard changes…"), .{ .key = "discard-document" }).clicked)
            {
                if (!self.confirm_discard) {
                    self.confirm_discard = true;
                    c.changed = true;
                } else self.edit_action = .discard;
            }
        }
        if (self.drafts.len != 0) {
            const row = ui.div(c).row().wFull().h(row_height).gap(m.inset).itemsCenter().scrollX();
            defer row.end();
            rows += 1;
            ui.text(c, translated(lang, "未保存：", "Unsaved:"), .{});
            for (self.drafts) |path| {
                const name = c.alloc().dupe(u8, path) catch @panic("draft tab: out of memory");
                if (ui.tabButton(c, path, name, if (self.selection) |selected| std.mem.eql(u8, path, selected) else false).clicked) self.draft_request = path;
            }
        }
        const note = self.edit_note orelse if (self.edit_private and self.edit != null)
            EditNote.private_draft
        else if (self.edit_memory_only)
            EditNote.memory_only
        else
            null;
        if (note) |value| {
            const message = switch (value) {
                .saved, .discarded => return rows * (row_height + m.gap),
                .conflict => translated(lang, "磁盘文件已变更或不安全；草稿仍保留。", "File changed on disk or is unsafe; your draft was kept."),
                .failed => translated(lang, "操作失败；未放弃草稿。", "Operation failed; your draft was not discarded."),
                .invalid_edit => translated(lang, "编辑未应用。仅支持有限大小的 UTF-8 文本。", "Edit rejected. Only bounded UTF-8 text is supported."),
                .private_draft => translated(lang, "私有文件草稿不会写入恢复日志。", "Private drafts are never written to recovery storage."),
                .memory_only => translated(lang, "此草稿仅保存在内存中。请保存后再关闭。", "This draft is only in memory. Save it before closing."),
                .recovered => translated(lang, "已恢复未保存的草稿。", "Recovered an unsaved draft."),
                .restricted => translated(lang, "受限项目只允许预览。信任此项目后才能保存。", "Restricted projects are read-only. Trust this project to save."),
                .limit => translated(lang, "草稿数量已达上限。请保存或放弃现有草稿。", "Draft limit reached. Save or discard a draft before editing another file."),
            };
            ui.text(c, message, .{ .color = c.theme.muted, .truncate = true });
            rows += 1;
        }
        return rows * (row_height + m.gap);
    }

    fn translated(lang: Locale, zh: []const u8, en: []const u8) []const u8 {
        return if (lang == .zh_cn) zh else en;
    }
};

test "source navigation clamps scalar positions and invalidates on replacement" {
    var space: Workspace = .{ .selection = "notes.md", .preview = .{ .lines = &.{ "a😀é", "尾" } } };
    space.jumpTo(0, 2);
    try std.testing.expect(space.show_source);
    try std.testing.expectEqual(@as(usize, 5), space.navigation.?.start);
    space.jumpTo(99, 99);
    try std.testing.expectEqual(@as(usize, 1), space.navigation.?.line);
    try std.testing.expectEqual(@as(usize, 3), space.navigation.?.start);
    const snapshot = space.documentSnapshot();
    space.clearNavigation();
    try std.testing.expect(space.navigation == null);
    try std.testing.expect(!std.meta.eql(snapshot, space.documentSnapshot()));
}

test "source navigation reveals a row outside the initial viewport" {
    const t = std.testing;
    var lines: [100][]const u8 = @splat("ordinary row");
    lines[99] = "distant target";
    var space: Workspace = .{
        .status = .ready,
        .selection = "notes.txt",
        .preview = .{ .lines = &lines },
    };
    defer space.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 600, .h = 320 } });
    defer tester.deinit();
    const view = ui.View.init(&space, struct {
        fn draw(model: *Workspace, c: *ui.Context) void {
            model.document(c, .en, 200);
        }
    }.draw);
    tester.frame(view);
    try t.expect(!tester.has("distant target"));
    space.jumpTo(99, 4);
    tester.frame(view);
    try tester.expectText("distant target");
    try t.expect(!space.navigation.?.reveal);
}

test "private preview and edit never publish a textbox, secret text, or a clipboard value" {
    const t = std.testing;
    var value = ui.EditBuffer.init(t.allocator);
    defer value.deinit();
    try value.setText("secret-editor-value");
    var space: Workspace = .{
        .status = .ready,
        .selection = ".env",
        .preview = .{ .lines = &.{"secret-preview-value"} },
        .edit = &value,
        .edit_dirty = true,
        .edit_private = true,
    };
    defer space.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 600, .h = 320 } });
    defer tester.deinit();
    const view = ui.View.init(&space, struct {
        fn draw(model: *Workspace, c: *ui.Context) void {
            model.document(c, .en, 200);
        }
    }.draw);
    tester.frame(view);
    try t.expectEqualStrings("secret-editor-value", (try tester.node("Document editor")).semantic.textbox.value.?);
    try tester.click("Document editor");
    try t.expectEqual((try tester.node("Document editor")).id, tester.ctx.focus);
    space.masked = true;
    tester.frame(view);
    try tester.expectText("Private file content is hidden.");
    try t.expect(!tester.has("Document editor"));
    try t.expect(!tester.has("secret-preview-value"));
    try t.expect(!tester.has("secret-editor-value"));
    try t.expect(space.documentLines() == null);
    tester.ctx.input.pushKey(.{ .key = .a, .mods = .{ .ctrl = true } });
    tester.ctx.input.pushKey(.{ .key = .c, .mods = .{ .ctrl = true } });
    tester.frame(view);
    try t.expect(tester.clip.text == null);
}

test "Workspace projects the source typeface and fades only reported ranges" {
    const t = std.testing;
    const line = "keep 😀 fade";
    const font: ui.text_system.Font = .{ .family = "Test code", .fallbacks = &.{"Test fallback"}, .features = &.{.{ .tag = "liga".*, .value = 0 }} };
    const face: settings.Typeface = .{ .font = font, .size = 20, .weight = .medium, .line_height = 1.7 };
    var space: Workspace = .{
        .status = .ready,
        .selection = "test.zig",
        .preview = .{ .lines = &.{line} },
        .buffer_typeface = face,
        .editor_appearance = .{ .unnecessary_code_fade = 0.25 },
        .lsp = .{ .status = .idle, .diagnostics = "unused binding" },
    };
    defer space.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 600, .h = 340 } });
    defer tester.deinit();
    const view = ui.View.init(&space, struct {
        fn draw(model: *Workspace, c: *ui.Context) void {
            model.document(c, .en, 240);
        }
    }.draw);
    tester.frame(view);
    try t.expect(tester.has("1"));
    const plain = (try tester.node(line)).content.text.style;
    try t.expectEqualDeep(font, plain.font);
    try t.expectEqual(face.size, plain.size);
    try t.expectEqual(face.weight, plain.weight);
    space.lsp.status = .ready;
    space.lsp.unnecessary = &.{.{ .start = .{ .line = 0, .character = 8 }, .end = .{ .line = 0, .character = 12 } }};
    tester.frame(view);
    var kept = false;
    var faded = false;
    for (tester.ctx.nodes.items) |node| if (node.content == .canvas) {
        for (node.content.canvas.shapes.items) |shape| if (shape == .text) {
            const run = shape.text;
            if (std.mem.eql(u8, run.str, "keep 😀 ")) kept = run.color.a == tester.ctx.theme.text.a;
            if (std.mem.eql(u8, run.str, "fade")) {
                try t.expectEqualDeep(font, run.style.font);
                faded = run.color.a == tester.ctx.theme.text.a * 0.75;
            }
        };
    };
    try t.expect(kept and faded);
    space.editor_appearance.?.unnecessary_code_fade = 0;
    space.lsp.status = .idle;
    tester.frame(view);
    try t.expect((try tester.node(line)).content == .text);
    var edit = ui.EditBuffer.init(t.allocator);
    defer edit.deinit();
    try edit.setText(line);
    space.edit = &edit;
    space.edit_read_only = true;
    tester.frame(view);
    try t.expectEqualStrings(line, (try tester.node("Document editor")).semantic.textbox.value.?);
    try t.expect((try tester.node("Document editor")).style.border == null);
    var editor_run = false;
    var editor_number = false;
    for (tester.ctx.nodes.items) |node| if (node.content == .canvas) {
        for (node.content.canvas.shapes.items) |shape| if (shape == .text) {
            if (std.mem.eql(u8, shape.text.str, "1")) editor_number = true;
            if (!std.mem.eql(u8, shape.text.str, line)) continue;
            try t.expectEqualDeep(font, shape.text.style.font);
            try t.expectEqual(face.size, shape.text.style.size);
            try t.expectEqual(face.weight, shape.text.style.weight);
            editor_run = true;
        };
    };
    try t.expect(editor_run);
    try t.expect(editor_number);
    try tester.click("Document editor");
    tester.typeText("ignored");
    try t.expectEqualStrings(line, edit.text());
    var zig: settings.editor.Override = .{ .name = "Zig" };
    zig.values[@backingInt(settings.editor.Id.tab_size)] = .{ .number = 2 };
    zig.values[@backingInt(settings.editor.Id.hard_tabs)] = .{ .flag = true };
    space.editor_settings.languages = &.{zig};
    space.language_name = "Zig";
    space.edit_read_only = false;
    tester.frame(view);
    try tester.click("Document editor");
    try t.expect((try tester.node("Document editor")).style.border == null);
    tester.key(.end, .{ .ctrl = true });
    tester.key(.tab, .{});
    space.editor_settings.global[@backingInt(settings.editor.Id.gutter_line_numbers)] = .{ .flag = false };
    space.edit = null;
    tester.frame(view);
    try t.expect(!tester.has("1"));
    try t.expectEqualStrings(line ++ "\t", edit.text());
    space.clearProject(t.allocator);
    try t.expectEqualDeep(face, space.buffer_typeface.?);
}

test "live source positions reject partial scalars and clamp through the final empty line" {
    const t = std.testing;
    var edit = ui.EditBuffer.init(t.allocator);
    defer edit.deinit();
    try edit.setText("é\r\n😀\n");
    var space: Workspace = .{ .selection = "notes.md", .edit = &edit };
    defer space.deinit(t.allocator);
    space.markSource(0, 1, 2);
    space.markSource(1, 0, 3);
    space.markSource(1, 0, 5);
    space.markSource(3, 0, 0);
    try t.expect(space.navigation == null);
    space.markSource(1, 0, 4);
    try t.expectEqual(ui.EditRange{ .start = 4, .end = 8 }, space.navigation.?.editor_range.?);
    space.jumpTo(99, 99);
    try t.expectEqual(@as(usize, 2), space.navigation.?.line);
    try t.expectEqual(ui.EditRange{ .start = 9, .end = 9 }, space.navigation.?.editor_range.?);
    space.masked = true;
    try t.expect(space.documentSnapshot() == null);
    try t.expect(space.documentLines() == null);
}
