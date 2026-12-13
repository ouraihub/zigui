//! Shows only the attribution matched to the focused draft and its current caret.
const std = @import("std");
const ui = @import("zigui_ui");
const E = @import("autocode_settings_contract").editor;
const Locale = @import("autocode_i18n").Locale;
const project = @import("autocode_project_contract");
const date = @import("git_history_date.zig");
const tr = @import("../settings/settings_content.zig").localized;

pub const Inline = struct {
    caret: ?usize = null,
    revision: u64 = 0,
    since: u64 = 0,
    digest: ?[32]u8 = null,
    position: ?struct { line: usize, end: usize } = null,

    pub fn clear(self: *Inline) void {
        self.* = .{};
    }

    /// Observe after the text field, only for its active, non-composing buffer.
    /// The caller clears state when switching buffers (revisions are buffer-local).
    pub fn observe(self: *Inline, c: *ui.Context, revision: u64, caret: usize) void {
        if (self.revision != revision) self.digest = null;
        if (self.revision != revision or self.caret != caret) {
            self.revision = revision;
            self.caret = caret;
            self.position = null;
            self.since = c.time_ms;
            c.changed = true;
        }
    }

    // Caller ensures the result is for the current workspace, relative path and HEAD.
    fn active(self: *Inline, c: *ui.Context, prefs: *const E.Settings, edit: *const ui.EditBuffer, result: ?*const project.GitBlame, location: E.version_control.InlineBlameLocation) ?Active {
        if (prefs.flag(.git_disable_git, null) or !prefs.flag(.git_inline_blame_enabled, null) or
            prefs.choice(E.version_control.InlineBlameLocation, .git_inline_blame_location, null) != location or
            self.revision != edit.revision or c.input.preedit != null or c.input.ime_commit != null) return null;
        const at = self.caret orelse return null;
        const blame = result orelse return null;
        if ((blame.status != .ready and blame.status != .partial) or blame.lines.len == 0) return null;
        const text = edit.text();
        if (at > text.len) return null;
        const due = self.since +| @as(u64, @intFromFloat(prefs.number(.git_inline_blame_delay_ms, null)));
        if (c.time_ms < due) {
            const wait: u32 = @intCast(due - c.time_ms);
            c.frame_after_ms = @min(c.frame_after_ms orelse wait, wait);
            return null;
        }
        if (self.digest == null) {
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
            self.digest = digest;
        }
        if (!std.mem.eql(u8, &self.digest.?, &blame.digest)) return null;
        if (self.position == null) {
            const end = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
            self.position = .{
                .line = std.mem.count(u8, text[0..at], "\n"),
                .end = if (end > 0 and end < text.len and text[end - 1] == '\r') end - 1 else end,
            };
        }
        const pos = self.position.?;
        const commit = attribution(blame, pos.line) orelse return null;
        return .{ .commit = commit, .end = pos.end };
    }

    pub fn options(self: *Inline, c: *ui.Context, locale: Locale, prefs: *const E.Settings, edit: *const ui.EditBuffer, result: ?*const project.GitBlame, opts: *ui.TextFieldOptions) void {
        const row = self.active(c, prefs, edit, result, .@"inline") orelse return;
        const previous = opts.decorations.annotations;
        const next = c.alloc().alloc(ui.TextFieldOptions.Decorations.Annotation, previous.len + 1) catch @panic("Git annotation");
        @memcpy(next[0..previous.len], previous);
        next[previous.len] = .{
            .range = .{ .start = row.end, .end = row.end },
            .text = textLabel(c, locale, prefs, row.commit),
            .trailing = .{
                .padding = prefs.number(.git_inline_blame_padding, null),
                .min_column = prefs.number(.git_inline_blame_min_column, null),
            },
        };
        opts.decorations.annotations = next;
    }

    pub fn status(self: *Inline, c: *ui.Context, locale: Locale, prefs: *const E.Settings, edit: *const ui.EditBuffer, result: ?*const project.GitBlame) ?[]const u8 {
        const row = self.active(c, prefs, edit, result, .status_bar) orelse return null;
        return textLabel(c, locale, prefs, row.commit);
    }
};

const Active = struct { commit: *const project.GitHistory.Commit, end: usize };

pub fn attribution(blame: *const project.GitBlame, line: usize) ?*const project.GitHistory.Commit {
    if (line >= blame.lines.len) return null;
    const index = blame.lines[line] orelse return null;
    return if (index < blame.commits.len) &blame.commits[index] else null;
}

fn textLabel(c: *ui.Context, locale: Locale, prefs: *const E.Settings, commit: *const project.GitHistory.Commit) []const u8 {
    const author = if (commit.author.len == 0) tr(locale, "Unknown author", "未知作者") else commit.author;
    const when = date.label(c.alloc(), locale, commit.timestamp, .default);
    return if (commit.summary.len != 0 and prefs.flag(.git_inline_blame_show_commit_summary, null))
        c.alloc().print("{s} · {s} — {s}", .{ author, when, commit.summary }) catch @panic("Git annotation text")
    else
        c.alloc().print("{s} · {s}", .{ author, when }) catch @panic("Git annotation text");
}

test "Git inline blame waits for the caret, checks text, and preserves LSP annotations" {
    const t = std.testing;
    const Model = struct {
        edit: ui.EditBuffer,
        state: Inline = .{},
        prefs: E.Settings = .{},
        blame: project.GitBlame,
        count: usize = 0,
        end: usize = 0,

        fn draw(self: *@This(), c: *ui.Context) void {
            var opts: ui.TextFieldOptions = .{ .decorations = .{ .annotations = &.{
                .{ .range = .{ .start = 3, .end = 3 }, .text = "Hint" },
            } } };
            self.state.options(c, .en, &self.prefs, &self.edit, &self.blame, &opts);
            self.count = opts.decorations.annotations.len;
            self.end = opts.decorations.annotations[self.count - 1].range.end;
            ui.text(c, opts.decorations.annotations[0].text, .{});
            if (self.count > 1) ui.text(c, opts.decorations.annotations[1].text, .{});
            if (self.state.status(c, .en, &self.prefs, &self.edit, &self.blame)) |text| ui.text(c, text, .{});
            self.state.observe(c, self.edit.revision, 1);
        }
    };
    var model: Model = .{
        .edit = .init(t.allocator),
        .blame = .{
            .arena = .init(t.allocator),
            .lines = &.{ 0, null },
            .commits = &.{.{ .oid = @splat(1), .parents = &.{}, .author = "Ada", .timestamp = 0, .summary = "Initial" }},
        },
    };
    defer model.edit.deinit();
    defer model.blame.deinit();
    try model.edit.setText("abc\r\nnext");
    std.crypto.hash.sha2.Sha256.hash(model.edit.text(), &model.blame.digest, .{});
    model.prefs.global[@backingInt(E.Id.git_inline_blame_enabled)] = .{ .flag = true };
    model.prefs.global[@backingInt(E.Id.git_inline_blame_delay_ms)] = .{ .number = 20 };
    model.prefs.global[@backingInt(E.Id.git_inline_blame_show_commit_summary)] = .{ .flag = true };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 400, .h = 200 } });
    defer tester.deinit();
    const view = ui.View.init(&model, Model.draw);
    tester.ctx.time_ms = 100;
    tester.frame(view);
    tester.ctx.time_ms = 119;
    tester.frame(view);
    try t.expectEqual(@as(usize, 1), model.count);
    tester.ctx.time_ms = 120;
    tester.frame(view);
    try t.expectEqual(@as(usize, 2), model.count);
    try t.expectEqual(@as(usize, 3), model.end);
    try tester.expectText("Hint");
    try tester.expectText("Ada · 01 Jan 1970 00:00 — Initial");
    model.prefs.global[@backingInt(E.Id.git_inline_blame_location)] = .{ .choice = @backingInt(E.version_control.InlineBlameLocation.status_bar) };
    model.prefs.global[@backingInt(E.Id.git_inline_blame_show_commit_summary)] = .{ .flag = false };
    tester.frame(view);
    try t.expectEqual(@as(usize, 1), model.count);
    try tester.expectText("Ada · 01 Jan 1970 00:00");
    try model.edit.setText("changed\nnext");
    tester.frame(view);
    tester.ctx.time_ms = 150;
    tester.frame(view);
    try t.expect(!tester.has("Ada · 01 Jan 1970 00:00"));
}
