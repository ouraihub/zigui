//! Field identity, navigation and editor services for the active, unmasked draft.
const std = @import("std");
const ui = @import("zigui_ui");
const settings = @import("autocode_settings_contract");
const Locale = @import("autocode_i18n").Locale;
const tr = @import("../settings/settings_content.zig").localized;
const Workspace = @import("workspace.zig").Workspace;
const LanguageService = @import("autocode_language_contract").State;
const doc_lsp = @import("../editor/editor_document_lsp.zig");
const linked_lsp = @import("../editor/editor_linked.zig");
const annotations = @import("../editor/editor_annotations.zig");
const options = @import("../editor/editor_options.zig");
const completion = @import("../editor/editor_completion.zig");

/// Build the document field in the selected file's revision and view scopes.
pub fn draw(
    self: *Workspace,
    c: *ui.Context,
    lang: Locale,
    selection: []const u8,
    edit: *ui.EditBuffer,
    face: settings.Typeface,
    viewport_height: f32,
    line_numbers: bool,
) void {
    c.key(selection);
    const slot = ui.div(c).wFull();
    defer slot.end();
    c.keyInt(self.view_epoch);
    const view_scope = ui.div(c).wFull();
    defer view_scope.end();
    c.keyInt(self.edit_generation);
    const field = ui.div(c).wFull();
    defer field.end();
    const prefs = &self.editor_settings;
    const allowed = !self.edit_read_only and !self.edit_private;
    if (allowed) self.outline_field_id = field.id();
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
    options.project(
        c.alloc(),
        &field_options,
        self.editor_appearance,
        prefs,
        self.language_name,
        line_numbers,
    );
    if (field_options.bookmarks_label != null)
        field_options.bookmarks_label = tr(lang, "Bookmark", "书签");
    if (field_options.folds_label != null)
        field_options.folds_label = tr(lang, "Fold code block", "折叠代码块");
    if (field_options.viewport.scroll) |*scroll| {
        if (prefs.choice(settings.editor.ShowScrollbar, .scrollbar_show, null) == .system and
            !self.system_auto_hide_scrollbars) scroll.bars = .always;
        scroll.vertical_name = tr(lang, "Vertical scrollbar", "编辑器垂直滚动条");
        scroll.horizontal_name = tr(lang, "Horizontal scrollbar", "编辑器水平滚动条");
        if (self.lsp.status == .ready)
            scroll.markers = options.diagnostics(c, prefs, self.lsp.diagnostic_lines);
    }
    if (!self.edit_dirty and !self.edit_private and !self.linked_preview) {
        if (self.git_markers) |marks| {
            @import("../editor/editor_git_gutter.zig").project(
                c,
                &field_options.viewport,
                prefs,
                marks,
                self.git_markers_due,
                face.size,
            );
        }
    }
    const id = field.id();
    const language = self.language_name;
    if (allowed) {
        annotations.options(c, id, edit, prefs, language, &self.lsp, &field_options);
        doc_lsp.options(
            c,
            id,
            edit,
            prefs,
            language,
            &self.lsp,
            &field_options,
            self.draft_spans,
            &self.syntax,
        );
        const linked = prefs.flag(.linked_edits, language);
        linked_lsp.options(c, id, edit, linked, &self.lsp, &field_options);
    }
    if (c.focusWithin(id))
        self.git_inline.options(c, lang, prefs, edit, self.currentBlame(), &field_options);
    prepareView(self, c, &field_options);
    const label = tr(lang, "Document editor", "文档编辑器");
    const reply = ui.textField(c, label, edit, field_options);
    if (reply.id == c.focus and !reply.composing and self.currentBlame() != null) {
        if (reply.selection) |range| self.git_inline.observe(c, edit.revision, range.end);
    } else self.git_inline.clear();
    if (field_options.capture_view != null and !reply.composing) {
        self.restore_view = null;
        self.view_revision = edit.revision;
        if (self.edit_private) {
            self.search_seed.len = 0;
        } else {
            @import("../navigation/search_seed.zig").capture(
                &self.search_seed,
                edit.text(),
                self.view_state.selection,
            );
        }
    }
    if (allowed) {
        doc_lsp.afterField(c, id, reply, edit, prefs, &self.lsp);
        const linked = prefs.flag(.linked_edits, language);
        linked_lsp.afterField(c, id, reply, edit, linked, &self.lsp);
        if (self.lsp.status == .ready and !reply.changed and !reply.composing) {
            const offset = if (c.input.released and c.input.ctrl_down)
                reply.hover_offset
            else if (reply.id == c.focus and c.input.keyPressed(.f12, .{}))
                if (reply.selection) |range| range.end else null
            else
                null;
            if (offset) |at| self.lsp.definition = linked_lsp.position(edit.text(), at);
        }
    }
    applyResponse(self, c, edit, reply);
    if (!self.edit_read_only) drawAssistance(self, c, lang, id, edit, reply);
}

// One-shot jumps precede restored scroll/caret state. Don't consume a reveal during IME.
fn prepareView(self: *Workspace, c: *ui.Context, field_options: *ui.TextFieldOptions) void {
    if (self.definition_jump) |target| {
        field_options.jump_to = target;
        field_options.jump_alignment = self.editor_settings.choice(
            ui.ListReveal.Alignment,
            .go_to_definition_scroll_strategy,
            null,
        );
        self.definition_jump = null;
    }
    if (field_options.jump_to != null)
        field_options.jump_focus = c.modal_scope == std.math.maxInt(u32);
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
}

fn applyResponse(
    self: *Workspace,
    c: *ui.Context,
    edit: *ui.EditBuffer,
    reply: ui.TextFieldResponse,
) void {
    if (self.toolbar_result.selection) |command| {
        if (ui.selectTextField(c, reply, edit, switch (command) {
            .all => .all,
            .line => .line,
            .clear => .clear,
        })) self.toolbar_result.selection = null;
    }
    self.edit_field_id = reply.id;
    self.edit_composing = reply.composing;
    if (reply.id == c.focus and !reply.composing and !self.edit_read_only) {
        for (c.input.keys()) |event| {
            if (event.key == .s and event.mods == (ui.input.Mods{ .ctrl = true }) and
                (self.edit_dirty or reply.changed)) self.edit_action = .save;
        }
    }
    if (reply.failure != null and self.edit_note != .invalid_edit) {
        self.edit_note = .invalid_edit;
        c.changed = true;
    }
    if (reply.changed and self.edit_note == .invalid_edit and reply.failure == null)
        self.edit_note = null;
}

const Overlays = struct {
    hover: @import("../editor/editor_assistance.zig").State = .{},
    suggestions: completion.State = .{},
    actions: @import("../editor/editor_actions.zig").State = .{},
};
fn drawAssistance(
    self: *Workspace,
    c: *ui.Context,
    lang: Locale,
    id: ui.Id,
    edit: *ui.EditBuffer,
    reply: ui.TextFieldResponse,
) void {
    var local_service: LanguageService = .{};
    const service = if (self.edit_private) &local_service else &self.lsp;
    const prefs = &self.editor_settings;
    c.key("editor-assistance-state");
    const overlays = ui.div(c);
    defer overlays.end();
    const state = c.useState(Overlays, overlays.id());
    const suggestions = &state.suggestions;
    completion.draw(
        suggestions,
        c,
        lang,
        reply,
        edit,
        prefs,
        self.language_name,
        service,
        self.system_auto_hide_scrollbars,
    );
    if (self.edit_private) return;
    const accepted = if (suggestions.accepted) suggestions.active_caret else null;
    state.hover.draw(c, lang, reply, edit, prefs, service, accepted);
    if (prefs.flag(.toolbar_code_actions, null))
        state.actions.draw(c, lang, reply, edit, service);
    if (prefs.choice(settings.editor.CodeLens, .code_lens, null) == .menu)
        annotations.lensMenu(c, "CodeLens", id, edit.revision, service);
}
