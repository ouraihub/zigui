//! Explicit, local-only Git write intents. The host rechecks workspace trust and identity.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const E = @import("autocode_settings_contract").editor;
const project = @import("autocode_project_contract");
const Result = project.GitPanelResult;
const tr = @import("../settings/settings_content.zig").localized;

pub const Request = union(enum) {
    init: []const u8,
    stage: []const u8,
    unstage: []const u8,
    stage_all,
    unstage_all,
    hunk: struct {
        path: []const u8,
        kind: project.GitHunk.Kind,
        span: project.GitHunk,
        diff: project.GitChange.Diff,
        index_digest: ?project.GitOid,
        work_exists: ?bool,
        head_oid: ?project.GitOid,
        head_digest: project.GitOid,
    },
    commit: struct {
        title: []const u8,
        name: []const u8,
        email: []const u8,
        index_digest: [20]u8,
        head_oid: ?[20]u8,
        head_digest: [20]u8,
        reviewed_files: usize,
    },
};

pub const Notice = enum { done, restricted, changed, locked, private_path, unsupported, failed };

pub const State = struct {
    request: ?Request = null,
    notice: ?Notice = null,
    review: bool = false,
    /// Null during repository initialization.
    commit_review: ?struct { digest: [20]u8, head: ?[20]u8, head_digest: [20]u8, files: usize } = null,
    title: ?ui.EditBuffer = null,
    name: ?ui.EditBuffer = null,
    email: ?ui.EditBuffer = null,

    pub fn reset(self: *State) void {
        self.clearFields();
        if (self.title) |*value| value.deinit();
        self.* = .{};
    }

    fn clearFields(self: *State) void {
        if (self.name) |*value| value.deinit();
        if (self.email) |*value| value.deinit();
        self.name = null;
        self.email = null;
    }

    pub fn drawNotice(self: *const State, c: *ui.Context, locale: Locale, row_h: f32) f32 {
        const notice = self.notice orelse return 0;
        const status = ui.div(c).h(row_h).wFull().justifyCenter().clip().shrink(0);
        defer status.end();
        ui.text(c, noticeText(locale, notice), .{ .truncate = true });
        return row_h + c.theme.controls.inset;
    }

    pub fn beginInit(self: *State) void {
        self.commit_review = null;
        self.review = true;
    }

    pub fn drawComposer(self: *State, c: *ui.Context, locale: Locale, prefs: *const E.Settings, snapshot: ?*const Result.Snapshot, trusted: bool, row_h: f32, editor_h: f32) void {
        if (trusted and editor_h > 0) {
            const message = tr(locale, "Enter commit message", "输入提交消息");
            _ = ui.textField(c, message, buffer(c, &self.title, 4096), .{
                .key = "git-commit-message",
                .placeholder = message,
                .viewport_height = editor_h,
                .padding = c.theme.controls.button_pad_y,
                .wrap = true,
            });
        }
        const footer = ui.div(c).row().wFull().h(row_h).itemsCenter().justifyEnd().shrink(0);
        defer footer.end();
        var staged: usize = 0;
        var conflict = false;
        if (snapshot) |current| for (current.changes) |change| {
            if (change.staged != null) staged += 1;
            conflict = conflict or change.staged == .conflict;
        };
        const ready = trusted and snapshot != null and staged != 0 and !conflict and !snapshot.?.limited and
            snapshot.?.index_digest != null and snapshot.?.head_digest != null;
        const title = if (self.title) |*value| subject(trimmed(value.text())) else "";
        if (titleTooLong(title, @intFromFloat(prefs.number(.git_panel_commit_title_max_length, null)))) {
            const warning = ui.div(c).w(0).grow(1).clip();
            ui.text(c, tr(locale, "Title too long", "标题过长"), .{ .color = c.theme.accent, .truncate = true });
            warning.end();
        }
        if (ui.button(c, tr(locale, "Review Commit…", "审核提交…"), .{ .disabled = !ready, .height = row_h, .truncate = true }).clicked) {
            const current = snapshot.?;
            self.commit_review = .{ .digest = current.index_digest.?, .head = current.head_oid, .head_digest = current.head_digest.?, .files = staged };
            self.review = true;
        }
    }

    pub fn drawRow(self: *State, c: *ui.Context, locale: Locale, path: []const u8, staged: bool, worktree: bool, height: f32) void {
        if (staged) {
            const label = c.alloc().print("{s}: {s}", .{ tr(locale, "Unstage", "取消暂存"), path }) catch @panic("Git action label");
            if (ui.iconButton(c, "git-unstage", label, .minus, .{ .size = height }).clicked) self.request = .{ .unstage = path };
        }
        if (worktree) {
            const label = c.alloc().print("{s}: {s}", .{ tr(locale, "Stage", "暂存"), path }) catch @panic("Git action label");
            if (ui.iconButton(c, "git-stage", label, .plus, .{ .size = height }).clicked) self.request = .{ .stage = path };
        }
    }

    pub fn drawReview(self: *State, c: *ui.Context, locale: Locale, prefs: *const E.Settings, result: ?*const Result) void {
        const row_h = @max(c.text.lineHeight(.{ .size = c.theme.font_size }) + 2 * c.theme.controls.button_pad_y, 26);
        const height = @min(c.size.h, 15 * row_h);
        const dialog = ui.dialog(c, "git-write-review", &self.review, .{ .w = @min(c.size.w, 520), .h = height }) orelse {
            if (self.request == null) self.clearFields();
            return;
        };
        defer dialog.end();
        const commit = self.commit_review;
        const title = if (commit != null) tr(locale, "Review Git Commit", "审核 Git 提交") else tr(locale, "Initialize Git Repository", "初始化 Git 仓库");
        dialog.setName(title);
        ui.text(c, title, .{ .weight = .semibold });
        ui.text(c, tr(locale, "Local operation only. No hooks or network requests.", "只操作本地仓库，不运行钩子或联网。"), .{ .wrap = true });
        var ready = false;
        const branch = prefs.get(.git_panel_fallback_branch_name, null).?.text;
        {
            const form = ui.scrollArea(c, "git-review-form", @max(row_h, height - 3 * row_h - 6 * c.theme.controls.gap));
            defer form.end();
            if (commit) |plan| {
                const current = if (result) |value| switch (value.*) {
                    .ready => &value.ready,
                    else => null,
                } else null;
                if (current == null or current.?.limited or !std.meta.eql(current.?.index_digest, @as(?[20]u8, plan.digest)) or
                    !std.meta.eql(current.?.head_oid, plan.head) or !std.meta.eql(current.?.head_digest, @as(?[20]u8, plan.head_digest)))
                {
                    self.notice = .changed;
                    dialog.dismiss();
                    return;
                }
                ui.textf(c, .{}, "{s}: {d}", .{ tr(locale, "Staged files", "暂存文件"), plan.files });
                const list_h = @min(4 * row_h, @as(f32, @floatFromInt(plan.files)) * row_h);
                const list = ui.virtualList(c, "review-staged-files", plan.files, row_h, list_h);
                var i: usize = 0;
                for (current.?.changes) |change| {
                    if (change.staged == null) continue;
                    defer i += 1;
                    if (i < list.first or i >= list.stop) continue;
                    c.key(change.path);
                    const row = ui.div(c).wFull().h(row_h).shrink(0).clip().justifyCenter();
                    ui.text(c, c.alloc().dupe(u8, change.path) catch @panic("Git review path"), .{ .truncate = true });
                    row.end();
                }
                list.end();
                const label = tr(locale, "Commit Message", "提交消息");
                const message = buffer(c, &self.title, 4096);
                _ = ui.textField(c, label, message, .{ .key = "git-title", .placeholder = label, .rows = 3, .wrap = true });
                const title_value = subject(trimmed(message.text()));
                const limit: usize = @intFromFloat(prefs.number(.git_panel_commit_title_max_length, null));
                if (titleTooLong(title_value, limit)) ui.text(c, tr(locale, "Commit title exceeds the configured length.", "提交标题超过设定的长度。"), .{ .wrap = true, .color = c.theme.accent });
                const name = field(c, &self.name, "git-name", tr(locale, "Author Name", "作者姓名"), 256);
                const email = field(c, &self.email, "git-email", tr(locale, "Author Email", "作者邮箱"), 256);
                ready = title_value.len > 0 and name.len > 0 and email.len > 0;
            } else {
                ui.textf(c, .{ .wrap = true }, "{s}: {s}", .{ tr(locale, "Fallback branch", "后备分支"), branch });
                ready = branch.len > 0;
            }
        }
        const actions = ui.div(c).row().wFull().gap(c.theme.controls.gap);
        defer actions.end();
        const submit = if (commit != null) tr(locale, "Commit Staged Files", "提交暂存文件") else tr(locale, "Initialize", "初始化");
        if (ui.button(c, submit, .{ .key = "git-confirm-write", .disabled = !ready, .variant = .primary }).clicked) {
            self.request = if (commit) |plan| .{ .commit = .{
                .title = trimmed(self.title.?.text()),
                .name = trimmed(self.name.?.text()),
                .email = trimmed(self.email.?.text()),
                .index_digest = plan.digest,
                .head_oid = plan.head,
                .head_digest = plan.head_digest,
                .reviewed_files = plan.files,
            } } else .{ .init = branch };
            dialog.dismiss();
        }
        if (ui.button(c, tr(locale, "Cancel", "取消"), .{ .key = "git-cancel-write" }).clicked) dialog.dismiss();
    }
};

fn trimmed(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

fn titleTooLong(title: []const u8, limit: usize) bool {
    return limit != 0 and (std.unicode.utf8CountCodepoints(title) catch title.len) > limit;
}

fn subject(message: []const u8) []const u8 {
    return message[0 .. std.mem.indexOfScalar(u8, message, '\n') orelse message.len];
}

fn buffer(c: *ui.Context, slot: *?ui.EditBuffer, max: usize) *ui.EditBuffer {
    if (slot.* == null) {
        slot.* = ui.EditBuffer.init(c.gpa);
        slot.*.?.max_bytes = max;
        slot.*.?.reject_nul = true;
    }
    return &slot.*.?;
}

fn field(c: *ui.Context, slot: *?ui.EditBuffer, key: []const u8, label: []const u8, max: usize) []const u8 {
    const value = buffer(c, slot, max);
    _ = ui.textField(c, label, value, .{ .key = key, .placeholder = label });
    return trimmed(value.text());
}

fn noticeText(locale: Locale, notice: Notice) []const u8 {
    return switch (notice) {
        .done => tr(locale, "Local Git operation completed.", "本地 Git 操作已完成。"),
        .restricted => tr(locale, "Git writes require a trusted project.", "写入 Git 仓库需要信任此项目。"),
        .changed => tr(locale, "Repository, file, or draft changed. Review and retry.", "仓库、文件或草稿已变化，请重新审核后重试。"),
        .locked => tr(locale, "The repository is locked by another operation.", "仓库已被其他操作锁定。"),
        .private_path => tr(locale, "Git operation blocked by private-path policy.", "私密路径规则阻止了 Git 操作。"),
        .unsupported => tr(locale, "This repository layout does not support local writes here.", "此仓库布局不支持在此处写入。"),
        .failed => tr(locale, "Could not perform the local Git operation.", "无法完成本地 Git 操作。"),
    };
}

test "Git write review counts Unicode characters rather than UTF-8 bytes" {
    try std.testing.expect(!titleTooLong("设😀", 2));
    try std.testing.expect(titleTooLong("设😀", 1));
    try std.testing.expect(!titleTooLong("设😀", 0));
}
