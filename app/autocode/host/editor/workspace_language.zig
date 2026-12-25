//! Project the active document into LSP and consume results on the UI thread.
const std = @import("std");
const base = @import("zigui_base");
const settings = @import("autocode_settings");
const lsp = @import("../../lsp/client/controller.zig");
const trust = @import("../workspace/workspace_trust.zig");
const definitions = @import("workspace_definition.zig");
const Workbench = @import("../../workbench.zig").Workbench;
const withoutBom = @import("workspace_preview.zig").withoutBom;

fn languageContext(self: *Workbench) lsp.Controller.Context {
    const space = &self.shell.workspace;
    const private = space.edit_private or space.linked_preview;
    const draft = if (!private and !space.edit_read_only) space.edit else null;
    const stamp: @TypeOf(self.language_edit) = if (draft) |edit|
        .{ .generation = space.edit_generation, .revision = edit.revision }
    else
        null;
    if (!std.meta.eql(self.language_edit, stamp)) {
        self.language_edit = stamp;
        _ = self.document_generation.next();
    }
    return .{
        .gpa = self.allocator,
        .io = self.io,
        .waker = self.window.waker(),
        .logger = self.log,
        .trace_clock = base.log.ioMonotonicClock(&self.io),
        .format_trace = if (self.editor.pending_format) |*pending| .{ .token = pending.token, .parent = pending.span.context() } else null,
        .root = trust.executionRoot(self),
        .root_inode = self.workspace_trust.inode,
        .allowed = trust.executionAllowed(self) and !private,
        .server = if (!private) if (space.language_name) |name| self.config.languageServer(name) else null else null,
        .path = if (private) null else self.selected,
        .text = if (draft) |edit| edit.text() else if (!private and space.preview == .lines)
            if (self.bytes) |bytes| withoutBom(bytes) else null
        else
            null,
        .generation = self.document_generation.value,
        .revision = if (draft) |edit| edit.revision else null,
        .diagnostics_max_severity = self.config.editor.choice(settings.editor.DiagnosticSeverity, .diagnostics_max_severity, null),
        .now_ms = self.window.ctx.time_ms,
        .diagnostics_pull = self.config.editor.flag(.diagnostics_lsp_pull_enabled, null),
        .diagnostics_pull_ms = @intFromFloat(self.config.editor.number(.diagnostics_lsp_pull_debounce_ms, null)),
        .definition_fallback = self.config.editor.choice(definitions.Fallback, .go_to_definition_fallback, null) == .find_all_references,
        .diagnostics_include_warnings = self.config.editor.flag(.diagnostics_include_warnings, null),
    };
}

/// Apply only navigation results for the current document.
pub fn beforeFrame(self: *Workbench) void {
    const space = &self.shell.workspace;
    const ctx = languageContext(self);
    definitions.invalidate(self, ctx);
    var storage: [32 * 1024]u8 = undefined;
    if (self.language.beforeFrame(&space.lsp, ctx, &storage)) |nav| {
        definitions.collect(self, ctx.generation, nav);
    }
    if (space.preview != .lines) return;
    const target = self.definition_target orelse return;
    self.definition_target = null;
    definitions.apply(self, target);
}

/// Handle the user selection before issuing requests for the next frame.
pub fn afterFrame(self: *Workbench) void {
    const space = &self.shell.workspace;
    const ctx = languageContext(self);
    if (space.lsp.definition != null) space.clearDefinitionResults();
    const stale_definition = space.lsp.definition != null and !definitions.sourceCurrent(self, ctx);
    if (stale_definition) space.lsp.definition = null;
    definitions.pick(self, ctx);
    self.language.afterFrame(&space.lsp, languageContext(self));
    if (stale_definition and ctx.allowed) {
        space.lsp.notice = .changed;
        ctx.waker.wake();
    }
}
