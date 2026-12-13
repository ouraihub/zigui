//! Refresh the Tree-sitter base once per settled draft revision.
const std = @import("std");
const Workbench = @import("../../workbench.zig").Workbench;
const Span = @import("autocode_settings").HighlightSpan;
pub const State = struct {
    stamp: ?struct { generation: usize, revision: u64 } = null,
    due: u64 = 0,
    spans: ?[]Span = null,
    ready: bool = false,

    pub fn clear(self: *State, app: *Workbench) void {
        if (self.spans) |old| app.allocator.free(old);
        self.* = .{};
        app.shell.workspace.draft_spans = &.{};
        app.shell.workspace.syntax_wait = null;
    }

    pub fn update(self: *State, app: *Workbench) void {
        const space = &app.shell.workspace;
        const draft = space.edit orelse return self.clear(app);
        if (space.edit_private or space.edit_read_only or space.masked or space.preview != .lines or
            app.config.editor.get(.semantic_tokens, space.language_name).?.choice == 2) return self.clear(app);
        const next: @TypeOf(self.stamp) = .{ .generation = space.edit_generation, .revision = draft.revision };
        const now = app.window.ctx.time_ms;
        if (!std.meta.eql(self.stamp, next)) {
            self.clear(app);
            self.stamp = next;
            self.due = now +| 100;
            if (std.mem.eql(u8, space.source, draft.text())) {
                space.draft_spans = space.source_spans;
                self.ready = true;
            }
        }
        if (self.ready) return;
        if (now < self.due) {
            space.syntax_wait = @intCast(self.due - now);
            return;
        }
        self.ready = true;
        space.syntax_wait = null;
        const entry = app.config.matchLanguage(app.selected orelse return) orelse return;
        const query = entry.query orelse return;
        self.spans = query.highlight(app.allocator, app.io, draft.text()) catch return;
        space.draft_spans = self.spans.?;
    }
};
