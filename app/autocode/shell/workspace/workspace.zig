//! Workspace presentation. The host owns every snapshot and preview supplied here.
const std = @import("std");
const ui = @import("zigui_ui");
const project = @import("autocode_project_contract");
const Locale = @import("autocode_i18n").Locale;
const markdown = @import("zigui_markdown");
const document_view = @import("../editor/markdown/view.zig");
const settings = @import("autocode_settings_contract");
const Span = settings.HighlightSpan;
const source_view = @import("workspace_source.zig");
const draft_bar = @import("draft_bar.zig");
const editor = @import("workspace_editor.zig");
const positions = @import("workspace_navigation.zig");
const tr = @import("../settings/settings_content.zig").localized;
pub const language_service = @import("../editor/language_service.zig");
pub const FileIcons = @import("file_icons.zig").Icons;
pub const FileIconsProvider = @import("file_icons.zig").Provider;
const toolbar = @import("../layout/toolbar.zig");
pub const ToolbarResult = toolbar.Result;
const project_tree = @import("project_tree.zig");

/// Project presentation state and intents. The host replaces borrowed data between frames.
pub const Workspace = struct {
    pub const Snapshot = positions.Snapshot;
    pub const DocumentLines = positions.DocumentLines;
    const Target = positions.Target;
    const LanguageService = @import("autocode_language_contract").State;
    pub const DefinitionResults = @import("../editor/definition_results.zig").Results;
    pub const DefinitionRow = @import("../editor/definition_results.zig").Row;
    pub const DefinitionMode = @import("../editor/definition_results.zig").Mode;
    pub const definition_max_radius = @import("../editor/definition_results.zig").max_radius;
    pub const definition_max_line_bytes = @import("../editor/definition_results.zig").max_line_bytes;

    pub const EditAction = draft_bar.EditAction;
    pub const EditNote = draft_bar.EditNote;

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
    git_markers_due: u64 = 0,
    git_blame: ?project.GitBlame = null,
    git_inline: @import("../git/git_history_inline.zig").Inline = .{},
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
    open_source: @import("../editor/document_tabs.zig").Source = .direct,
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
    markdown_resources: ?@import("../editor/markdown/actions.zig").Resources = null,
    markdown_jump: @import("../editor/markdown/actions.zig").Jump = .{},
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
    tree_state: project_tree.State = .{},
    /// Optional display name for the synthetic root of the project snapshot.
    tree_root_name: ?[]const u8 = null,
    outline_field_id: ?ui.Id = null,
    toolbar_state: toolbar.State = .{},
    toolbar_result: ToolbarResult = .{},

    pub fn deinit(self: *Workspace, allocator: std.mem.Allocator) void {
        self.clearDefinitionResults();
        self.tree_state.deinit(allocator);
        self.clearBlame();
        self.* = undefined;
    }

    pub fn clearBlame(self: *Workspace) void {
        if (self.git_blame) |*result| result.deinit();
        self.git_blame = null;
        self.git_inline.clear();
    }

    pub fn currentBlame(self: *const Workspace) ?*const project.GitBlame {
        if (self.edit_dirty or self.edit_private or self.linked_preview or
            self.masked or self.edit_read_only) return null;
        const result = if (self.git_blame) |*item| item else return null;
        const path = self.selection orelse return null;
        return if (std.mem.eql(u8, result.path, path)) result else null;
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
        self.tree_state.setEntries(entries, self.selection);
    }

    pub fn canRevealSelection(self: *const Workspace) bool {
        return self.status == .ready and
            self.tree_state.canReveal(self.entries, self.selection, &self.editor_settings);
    }

    pub fn revealSelection(self: *Workspace, gpa: std.mem.Allocator) bool {
        if (self.status != .ready) return false;
        return self.tree_state.reveal(
            gpa,
            self.entries,
            self.selection,
            &self.editor_settings,
            true,
        );
    }

    /// Call after the host commits a new active file (or the tree for that file arrives).
    /// Unlike an explicit reveal command this never transfers keyboard focus.
    pub fn autoRevealSelection(self: *Workspace, gpa: std.mem.Allocator) bool {
        if (self.status != .ready or
            !self.editor_settings.flag(.project_panel_auto_reveal_entries, null)) return false;
        return self.tree_state.reveal(
            gpa,
            self.entries,
            self.selection,
            &self.editor_settings,
            false,
        );
    }

    pub fn tree(self: *Workspace, c: *ui.Context, lang: Locale, height: f32) void {
        const opts: ui.TextOptions = .{ .color = c.theme.muted, .wrap = true };
        switch (self.status) {
            .absent => ui.text(c, lang.text(.no_project), opts),
            .loading => ui.text(c, lang.text(.loading), opts),
            .failed => ui.text(c, lang.text(.scan_failed), opts),
            .ready => project_tree.draw(self, c, lang, height),
        }
    }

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
        self.outline_field_id = null;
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
            const width = std.unicode.utf8ByteSequenceLength(bytes[start]) catch 1;
            start += @min(bytes.len - start, width);
        }
        self.setTarget(index, bytes, start, start, true, center);
    }

    /// Mark byte boundaries in a logical source row, independently of LSP state.
    pub fn markSource(self: *Workspace, line: usize, start: usize, end: usize) void {
        self.markSourceWithCenter(line, start, end, false);
    }

    pub fn markSourceWithCenter(
        self: *Workspace,
        line: usize,
        start: usize,
        end: usize,
        center: bool,
    ) void {
        var rows = self.documentLines() orelse return;
        for (0..line) |_| _ = rows.next() orelse return;
        self.setTarget(line, rows.next() orelse return, start, end, false, center);
    }

    fn setTarget(
        self: *Workspace,
        line: usize,
        bytes: []const u8,
        start: usize,
        end: usize,
        focus_editor: bool,
        center: bool,
    ) void {
        self.navigation = Target.init(
            self.documentSnapshot() orelse return,
            self.edit,
            line,
            bytes,
            start,
            end,
            focus_editor,
            center,
        ) orelse return;
        self.compare_draft = false;
        self.show_source = true;
    }

    /// Render the selected document without retaining any frame allocations.
    pub fn document(self: *Workspace, c: *ui.Context, lang: Locale, height: f32) void {
        self.outline_field_id = null;
        if (self.navigation) |target| {
            if (!std.meta.eql(@as(?Snapshot, target.snapshot), self.documentSnapshot()))
                self.navigation = null;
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
        const markdown_height = self.markdownTabs(c, lang);
        const draft_height = self.draftBar(c, lang);
        const prefs = &self.editor_settings;
        const comparing = self.edit != null and self.compare_draft and self.edit_dirty and
            self.preview == .lines;
        const formatted = self.markdown_doc != null and !self.show_source and !comparing;
        const has_editor = self.edit != null and !self.masked and !formatted and !comparing;
        const toolbar_visible = prefs.flag(.toolbar_breadcrumbs, null) or
            prefs.flag(.toolbar_quick_actions, null) or
            (has_editor and !self.edit_read_only and prefs.flag(.toolbar_selections_menu, null));
        self.toolbar_result = if (toolbar_visible)
            toolbar.draw(
                &self.toolbar_state,
                c,
                lang,
                selection,
                prefs,
                has_editor,
                self.edit_read_only,
                self.canRevealSelection(),
                self.documentSnapshot() != null,
            )
        else
            .{};
        const toolbar_height = if (toolbar_visible) toolbar.height + c.theme.controls.gap else 0;
        const reserved = markdown_height + draft_height + toolbar_height;
        const viewport = @max(0, height - reserved);
        const line_numbers = self.toolbar_state.line_numbers orelse
            prefs.flag(.gutter_line_numbers, null);
        if (self.masked) {
            const message = tr(lang, "Private file content is hidden.", "私有文件内容已隐藏。");
            return ui.text(c, message, opts);
        }
        if (formatted) {
            document_view.render(c, selection, self.markdown_doc.?, viewport, .{
                .prose = self.markdown_typeface,
                .code = self.markdown_code_font,
                .locale = lang,
                .actions = .{
                    .resources = self.markdown_resources,
                    .base = selection,
                    .jump = &self.markdown_jump,
                },
                .max_width = if (prefs.flag(.markdown_limit_width, null))
                    prefs.number(.markdown_max_width, null)
                else
                    null,
            });
            return;
        }
        const face = self.buffer_typeface orelse settings.Typeface{ .size = self.font_size };
        if (self.edit) |edit| {
            if (comparing) {
                @import("../editor/editor_diff.zig").draw(
                    c,
                    self.preview.lines,
                    edit.text(),
                    prefs,
                    self.language_name,
                    height - reserved,
                    face.size,
                );
                return;
            }
            editor.draw(self, c, lang, selection, edit, face, viewport, line_numbers);
            return;
        }
        switch (self.preview) {
            .none, .loading => ui.text(c, lang.text(.reading), opts),
            .invalid => ui.text(c, lang.text(.invalid_text), opts),
            .oversized => ui.text(c, lang.text(.too_large), opts),
            .failed => ui.text(c, lang.text(.read_failed), opts),
            .image => |preview| @import("../editor/image_viewer.zig").draw(
                c,
                lang,
                preview.image,
                preview.file_bytes,
                viewport,
                prefs.choice(settings.editor.ImageUnit, .image_viewer_unit, null) == .decimal,
            ),
            .lines => |lines| {
                if (lines.len == 0) return ui.text(c, lang.text(.empty_file), opts);
                source_view.draw(c, .{
                    .path = selection,
                    .lines = lines,
                    .bytes = self.source,
                    .spans = self.source_spans,
                    .syntax = &self.syntax,
                    .face = face,
                    .emphasize_definitions = self.buffer_typeface == null,
                    .line_numbers = line_numbers,
                    .fade = if (self.editor_appearance) |a| a.unnecessary_code_fade else 0,
                }, prefs, viewport, &self.lsp, if (self.navigation) |*target| target else null);
            },
        }
    }

    fn markdownTabs(self: *Workspace, c: *ui.Context, lang: Locale) f32 {
        if (self.masked or self.markdown_doc == null) return 0;
        const m = c.theme.controls;
        const bar_height = c.theme.font_size * 1.5 + 2 * m.button_pad_y;
        const row = ui.div(c).row().wFull().h(bar_height).gap(m.inset).itemsCenter();
        defer row.end();
        const formatted = lang.text(.markdown_preview);
        if (ui.tabButton(c, "formatted", formatted, !self.show_source).clicked) {
            self.show_source = false;
            self.compare_draft = false;
        }
        if (ui.tabButton(c, "source", lang.text(.markdown_source), self.show_source).clicked) {
            self.show_source = true;
            self.compare_draft = false;
        }
        return bar_height + m.gap;
    }

    fn draftBar(self: *Workspace, c: *ui.Context, lang: Locale) f32 {
        const bar: draft_bar.Bar = .{
            .dirty = self.edit != null and self.edit_dirty,
            .masked = self.masked,
            .read_only = self.edit_read_only,
            .can_compare = !self.masked and self.preview == .lines,
            .comparing = &self.compare_draft,
            .show_source = &self.show_source,
            .confirm_discard = &self.confirm_discard,
            .action = &self.edit_action,
            .drafts = self.drafts,
            .selection = self.selection,
            .request = &self.draft_request,
            .note = self.edit_note orelse if (self.edit_private and self.edit != null)
                EditNote.private_draft
            else if (self.edit_memory_only)
                EditNote.memory_only
            else
                null,
        };
        return bar.draw(c, lang);
    }
};

test {
    _ = @import("workspace_test.zig");
}
