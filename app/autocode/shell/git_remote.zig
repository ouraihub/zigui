//! Fetch / Pull / Push controls in the Git dock. Pull and push are reviewed; the host runs git.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const remote = @import("autocode_project_contract").git_remote;
const tr = @import("settings_content.zig").localized;
const Plan = remote.Plan;
const Request = remote.Request;
const Outcome = remote.Outcome;

/// A credential question from git, owned by the host until answered or canceled.
pub const Prompt = struct { title: []const u8, text: []const u8, secret: bool };

pub const State = struct {
    /// Host-owned snapshot of the repository's remotes, refreshed when the dock opens.
    plan: ?*const Plan = null,
    /// A reviewed operation for the host to start; strings borrow `plan`.
    request: ?Request = null,
    running: ?enum { fetch, pull, push } = null,
    outcome: ?Outcome = null,
    /// Set by the host while git waits for credentials.
    prompt: ?Prompt = null,
    /// Filled when the prompt is answered or dismissed; the host wipes it.
    reply: ?union(enum) { answer: []const u8, cancel } = null,
    cancel_requested: bool = false,
    review: ?Review = null,
    secret: ?ui.EditBuffer = null,
    /// Owns outcome text after the host frees the run. Each `keep` appends.
    kept: [1024]u8 = undefined,
    kept_len: usize = 0,

    const Review = struct {
        kind: enum { fetch, pull, push },
        remote: usize = 0,
        force: bool = false,
        rebase: bool = false,
    };

    pub fn deinit(self: *State) void {
        self.wipeSecret();
        if (self.secret) |*value| value.deinit();
        self.* = .{};
    }

    fn wipeSecret(self: *State) void {
        const value = if (self.secret) |*buffer| buffer else return;
        std.crypto.secureZero(u8, @constCast(value.text()));
        value.setText("") catch {};
    }

    /// Host: copies outcome text into shell-owned storage, truncated when full.
    /// Call `resetKept` before copying a new outcome.
    pub fn keep(self: *State, text: []const u8) []const u8 {
        const n = @min(text.len, self.kept.len - self.kept_len);
        const start = self.kept_len;
        @memcpy(self.kept[start..][0..n], text[0..n]);
        self.kept_len += n;
        return self.kept[start..][0..n];
    }

    pub fn resetKept(self: *State) void {
        self.kept_len = 0;
    }

    /// Fetch, Pull and Push for the branch row. Pull, push and multi-remote fetch open a review.
    pub fn drawButtons(self: *State, c: *ui.Context, locale: Locale, trusted: bool, size: f32) void {
        const plan = self.plan;
        const has_remote = plan != null and plan.?.remotes.len != 0;
        const busy = self.running != null;
        const fetch_label = tr(locale, "Fetch", "获取");
        if (busy) {
            if (ui.iconButton(c, "git-remote-cancel", tr(locale, "Cancel Remote Operation", "取消远程操作"), .close, .{ .size = size }).clicked) self.cancel_requested = true;
            return;
        }
        if (ui.iconButton(c, "git-fetch", fetch_label, .arrow_down, .{ .size = size, .disabled = !trusted or !has_remote }).clicked) {
            if (plan.?.remotes.len == 1) {
                self.request = .{ .fetch = plan.?.remotes[0].name };
            } else self.review = .{ .kind = .fetch };
        }
        if (ui.iconButton(c, "git-pull", tr(locale, "Pull", "拉取"), .refresh, .{ .size = size, .disabled = !trusted or !has_remote or plan.?.branch == null }).clicked) {
            self.review = .{ .kind = .pull, .remote = pullRemote(plan.?) };
        }
        if (ui.iconButton(c, "git-push", tr(locale, "Push", "推送"), .arrow_up, .{ .size = size, .disabled = !trusted or !has_remote or plan.?.branch == null }).clicked) {
            self.review = .{ .kind = .push, .remote = defaultRemote(plan.?) };
        }
    }

    pub fn drawNotice(self: *const State, c: *ui.Context, locale: Locale, row_h: f32) f32 {
        const text = if (self.running) |kind| switch (kind) {
            .fetch => tr(locale, "Fetching…", "正在获取…"),
            .pull => tr(locale, "Pulling…", "正在拉取…"),
            .push => tr(locale, "Pushing…", "正在推送…"),
        } else if (self.outcome) |value| outcomeText(c, locale, value) else return 0;
        const row = ui.div(c).h(row_h).wFull().justifyCenter().clip().shrink(0);
        defer row.end();
        const failed = self.running == null and self.outcome != null and (self.outcome.? == .failed or self.outcome.? == .git_missing);
        const danger: ui.Color = if (c.theme.text.r > 0.5) .hex(0xff9393) else .hex(0xb32e36);
        ui.text(c, text, .{ .truncate = true, .color = if (failed) danger else c.theme.text });
        return row_h + c.theme.controls.inset;
    }

    /// Dialogs: the push / multi-remote fetch review and the credential prompt.
    pub fn drawDialogs(self: *State, c: *ui.Context, locale: Locale, trusted: bool) void {
        if (!trusted) self.review = null;
        if (self.prompt) |prompt| self.drawPrompt(c, locale, prompt);
        if (self.review != null) self.drawReview(c, locale);
    }

    fn drawPrompt(self: *State, c: *ui.Context, locale: Locale, prompt: Prompt) void {
        if (self.reply != null) return;
        var open = true;
        const dialog = ui.dialog(c, "git-askpass", &open, .{ .w = @min(c.size.w, 520), .h = 220 }) orelse return self.dismissPrompt();
        defer dialog.end();
        dialog.setName(prompt.title);
        const m = c.theme.controls;
        ui.text(c, prompt.title, .{ .weight = .semibold, .truncate = true });
        ui.text(c, prompt.text, .{ .wrap = true });
        if (self.secret == null) {
            self.secret = ui.EditBuffer.init(c.gpa);
            self.secret.?.max_bytes = 4096;
            self.secret.?.reject_nul = true;
        }
        const field = ui.textField(c, prompt.text, &self.secret.?, .{ .key = "git-askpass-field", .password = prompt.secret });
        if (!c.focusWithin(dialog.panel.id())) c.setFocus(field.id);
        const footer = ui.div(c).row().wFull().gap(m.gap).justifyEnd().shrink(0);
        defer footer.end();
        const submit = ui.button(c, tr(locale, "Continue", "继续"), .{ .key = "git-askpass-submit", .variant = .primary }).clicked or field.submitted;
        if (submit) {
            self.reply = .{ .answer = self.secret.?.text() };
            dialog.dismiss();
        }
        if (ui.button(c, tr(locale, "Cancel", "取消"), .{ .key = "git-askpass-cancel" }).clicked or !open) self.dismissPrompt();
    }

    fn dismissPrompt(self: *State) void {
        if (self.reply == null) self.reply = .cancel;
    }

    /// Called by the host after it has delivered the reply.
    pub fn clearReply(self: *State) void {
        self.wipeSecret();
        self.reply = null;
        self.prompt = null;
    }

    fn drawReview(self: *State, c: *ui.Context, locale: Locale) void {
        const plan = self.plan orelse {
            self.review = null;
            return;
        };
        var review = &self.review.?;
        if (plan.remotes.len == 0 or review.remote >= plan.remotes.len or (review.kind != .fetch and plan.branch == null)) {
            self.review = null;
            return;
        }
        var open = true;
        const m = c.theme.controls;
        const title = switch (review.kind) {
            .push => tr(locale, "Review Push", "确认推送"),
            .pull => tr(locale, "Pull From", "从指定远程仓库拉取"),
            .fetch => tr(locale, "Fetch From", "获取自"),
        };
        const dialog = ui.dialog(c, "git-remote-review", &open, .{ .w = @min(c.size.w, 560), .h = @min(c.size.h, 380) }) orelse {
            self.review = null;
            return;
        };
        defer dialog.end();
        dialog.setName(title);
        ui.text(c, title, .{ .weight = .semibold });
        for (plan.remotes, 0..) |item, index| {
            // The label (name and URL) is unique per remote and is the row's identity.
            const label = c.alloc().print("{s}  ·  {s}", .{ item.name, item.url }) catch @panic("Git remote label");
            if (ui.button(c, label, .{ .variant = if (index == review.remote) .primary else .ghost, .truncate = true }).clicked) review.remote = index;
        }
        const target = plan.remotes[review.remote];
        var request: Request = .{ .fetch = target.name };
        if (review.kind == .push) {
            const local = plan.branch.?;
            const upstream = if (plan.upstream) |u| if (std.mem.eql(u8, u.remote, target.name)) u else null else null;
            const remote_branch = if (upstream) |u| u.branch else local;
            ui.textf(c, .{ .wrap = true }, "{s}: {s} → {s}/{s}", .{ tr(locale, "Branch", "分支"), local, target.name, remote_branch });
            if (upstream == null) ui.text(c, tr(locale, "Sets this remote branch as the upstream.", "将把该远程分支设为上游。"), .{ .color = c.theme.muted, .wrap = true });
            _ = ui.checkbox(c, tr(locale, "Force push (with lease)", "强制推送（带租约保护）"), &review.force);
            request = .{ .push = .{ .remote = target.name, .local = local, .remote_branch = remote_branch, .set_upstream = upstream == null, .force_with_lease = review.force } };
        } else if (review.kind == .pull) {
            const local = plan.branch.?;
            const branch = pullBranch(plan, target.name);
            ui.textf(c, .{ .wrap = true }, "{s}: {s} ← {s}/{s}", .{ tr(locale, "Branch", "分支"), local, target.name, branch });
            ui.text(c, tr(locale, "Updates the working tree. Uncommitted changes git cannot merge stop the pull.", "会更新工作区。若有 Git 无法合并的未提交更改，拉取会中止。"), .{ .color = c.theme.muted, .wrap = true });
            _ = ui.checkbox(c, tr(locale, "Pull (Rebase)", "拉取（变基）"), &review.rebase);
            request = .{ .pull = .{ .remote = target.name, .branch = branch, .rebase = review.rebase } };
        } else if (plan.remotes.len > 1) {
            if (ui.button(c, tr(locale, "Fetch All Remotes", "获取全部远程"), .{ .key = "git-fetch-all" }).clicked) {
                self.request = .{ .fetch = null };
                dialog.dismiss();
                self.review = null;
                return;
            }
        }
        const footer = ui.div(c).row().wFull().gap(m.gap).justifyEnd().shrink(0);
        defer footer.end();
        const confirm = switch (review.kind) {
            .push => tr(locale, "Confirm Push", "确认推送"),
            .pull => tr(locale, "Confirm Pull", "确认拉取"),
            .fetch => tr(locale, "Confirm Fetch", "确认获取"),
        };
        if (ui.button(c, confirm, .{ .key = "git-remote-confirm", .variant = .primary }).clicked) {
            self.request = request;
            dialog.dismiss();
        }
        if (ui.button(c, tr(locale, "Cancel", "取消"), .{ .key = "git-remote-cancel-review" }).clicked) dialog.dismiss();
        if (self.request != null or !open) self.review = null;
    }
};

/// Push prefers pushRemote, then the upstream's remote, then the first remote.
fn defaultRemote(plan: *const Plan) usize {
    const wanted = plan.push_remote orelse if (plan.upstream) |u| u.remote else return 0;
    for (plan.remotes, 0..) |item, index| if (std.mem.eql(u8, item.name, wanted)) return index;
    return 0;
}

/// Pull prefers the upstream's remote, then the first remote.
fn pullRemote(plan: *const Plan) usize {
    const wanted = if (plan.upstream) |u| u.remote else return 0;
    for (plan.remotes, 0..) |item, index| if (std.mem.eql(u8, item.name, wanted)) return index;
    return 0;
}

/// The upstream branch when pulling from its remote; otherwise the same-named branch, as Rust
/// passes the current branch name when there is no upstream.
fn pullBranch(plan: *const Plan, name: []const u8) []const u8 {
    if (plan.upstream) |u| if (std.mem.eql(u8, u.remote, name)) return u.branch;
    return plan.branch.?;
}

fn outcomeText(c: *ui.Context, locale: Locale, outcome: Outcome) []const u8 {
    return switch (outcome) {
        .up_to_date => tr(locale, "Already up to date", "已是最新"),
        .fetched => |name| if (name) |n| c.alloc().print("{s} {s}", .{ tr(locale, "Synchronized with", "已同步"), n }) catch @panic("Git outcome") else tr(locale, "Synchronized with remotes", "已与全部远程同步"),
        .pushed => |p| c.alloc().print("{s} {s} → {s}", .{ tr(locale, "Pushed", "已推送"), p.branch, p.remote }) catch @panic("Git outcome"),
        .pulled => |p| pulledText(c, locale, p),
        .canceled => tr(locale, "Remote operation canceled", "远程操作已取消"),
        .failed => |message| c.alloc().print("{s}: {s}", .{ tr(locale, "Git failed", "Git 失败"), message }) catch @panic("Git outcome"),
        .git_missing => tr(locale, "Git was not found on PATH.", "PATH 中找不到 Git。"),
    };
}

/// Rust remote_output.rs success messages, with the zh-CN catalog wording.
fn pulledText(c: *ui.Context, locale: Locale, p: remote.Pulled) []const u8 {
    const a = c.alloc();
    const r = p.remote;
    const zh = locale == .zh_cn;
    return (switch (p.kind) {
        .fast_forward => if (p.files) |n|
            (if (zh) a.print("已从 {s} 收到 {d} 个文件更改", .{ r, n }) else if (n == 1) a.print("Received 1 file change from {s}", .{r}) else a.print("Received {d} file changes from {s}", .{ n, r }))
        else if (zh) a.print("已从 {s} 快进", .{r}) else a.print("Fast forwarded from {s}", .{r}),
        .merged => if (p.files) |n|
            (if (zh) a.print("已从 {s} 合并 {d} 个文件更改", .{ r, n }) else if (n == 1) a.print("Merged 1 file change from {s}", .{r}) else a.print("Merged {d} file changes from {s}", .{ n, r }))
        else if (zh) a.print("已从 {s} 合并", .{r}) else a.print("Merged from {s}", .{r}),
        .rebased => if (zh) a.print("已成功基于 {s} 变基", .{r}) else a.print("Successfully rebased from {s}", .{r}),
        .other => if (zh) a.print("已成功从 {s} 拉取", .{r}) else a.print("Successfully pulled from {s}", .{r}),
    }) catch @panic("Git outcome");
}

test "Git push is reviewed, offers force with lease, and credential prompts mask secrets" {
    const t = std.testing;
    const Fixture = struct {
        state: State = .{},
        trusted: bool = true,

        fn draw(self: *@This(), c: *ui.Context) void {
            const row = ui.div(c).row().wFull().h(32);
            self.state.drawButtons(c, .en, self.trusted, 28);
            row.end();
            self.state.drawDialogs(c, .en, self.trusted);
        }
    };
    var plan: Plan = .{
        .arena = .init(t.allocator),
        .remotes = &.{ .{ .name = "origin", .url = "https://example.test/a.git" }, .{ .name = "fork", .url = "C:\\fork" } },
        .branch = "main",
        .upstream = .{ .remote = "origin", .branch = "trunk" },
        .push_remote = "fork",
    };
    defer plan.deinit();
    var fixture: Fixture = .{ .state = .{ .plan = &plan } };
    defer fixture.state.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 800, .h = 600 } });
    defer tester.deinit();
    const view = ui.View.init(&fixture, Fixture.draw);
    tester.frame(view);
    try tester.click("Push");
    tester.frame(view);
    // pushRemote wins; a remote other than the upstream's sets the upstream.
    try tester.expectText("Branch: main → fork/main");
    try tester.expectText("Sets this remote branch as the upstream.");
    try tester.click("origin  ·  https://example.test/a.git");
    tester.frame(view);
    try tester.expectText("Branch: main → origin/trunk");
    try tester.click("Force push (with lease)");
    try tester.click("Confirm Push");
    const push = fixture.state.request.?.push;
    try t.expectEqualStrings("origin", push.remote);
    try t.expectEqualStrings("trunk", push.remote_branch);
    try t.expect(push.force_with_lease and !push.set_upstream);
    tester.frame(view);
    try t.expect(fixture.state.review == null);

    // Two remotes: Fetch asks which one, or all.
    fixture.state.request = null;
    try tester.click("Fetch");
    tester.frame(view);
    try tester.click("Fetch All Remotes");
    try t.expectEqual(@as(?[]const u8, null), fixture.state.request.?.fetch);

    fixture.state.request = null;
    fixture.state.running = .push;
    fixture.state.prompt = .{ .title = "git push origin", .text = "Password for 'https://ada@example.test':", .secret = true };
    tester.frame(view);
    try tester.expectText("git push origin");
    try t.expect(!tester.has("Fetch"));
    try tester.click("Cancel");
    try t.expect(fixture.state.reply.? == .cancel);
    fixture.state.clearReply();
    tester.frame(view);
    try tester.click("Cancel Remote Operation");
    try t.expect(fixture.state.cancel_requested);

    // Untrusted projects cannot start remote operations.
    fixture.state = .{ .plan = &plan };
    fixture.trusted = false;
    tester.frame(view);
    try tester.click("Push");
    tester.frame(view);
    try t.expect(fixture.state.review == null and fixture.state.request == null);
}

test "Git pull is reviewed, offers rebase, and reports what git did" {
    const t = std.testing;
    const Fixture = struct {
        state: State = .{},
        trusted: bool = true,

        fn draw(self: *@This(), c: *ui.Context) void {
            const row = ui.div(c).row().wFull().h(32);
            self.state.drawButtons(c, .en, self.trusted, 28);
            row.end();
            _ = self.state.drawNotice(c, .en, 24);
            self.state.drawDialogs(c, .en, self.trusted);
        }
    };
    var plan: Plan = .{
        .arena = .init(t.allocator),
        .remotes = &.{ .{ .name = "origin", .url = "https://example.test/a.git" }, .{ .name = "fork", .url = "C:\\fork" } },
        .branch = "main",
        .upstream = .{ .remote = "origin", .branch = "trunk" },
        .push_remote = "fork",
    };
    defer plan.deinit();
    var fixture: Fixture = .{ .state = .{ .plan = &plan } };
    defer fixture.state.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 800, .h = 600 } });
    defer tester.deinit();
    const view = ui.View.init(&fixture, Fixture.draw);
    tester.frame(view);

    // Pull defaults to the upstream's remote and branch, not pushRemote.
    try tester.click("Pull");
    tester.frame(view);
    try tester.expectText("Branch: main ← origin/trunk");
    try tester.click("Confirm Pull");
    const first = fixture.state.request.?.pull;
    try t.expectEqualStrings("origin", first.remote);
    try t.expectEqualStrings("trunk", first.branch);
    try t.expect(!first.rebase);

    // Another remote has no upstream, so the current branch name is pulled; rebase is opt-in.
    fixture.state.request = null;
    tester.frame(view);
    try tester.click("Pull");
    tester.frame(view);
    try tester.click("fork  ·  C:\\fork");
    tester.frame(view);
    try tester.expectText("Branch: main ← fork/main");
    try tester.click("Pull (Rebase)");
    try tester.click("Confirm Pull");
    const second = fixture.state.request.?.pull;
    try t.expectEqualStrings("fork", second.remote);
    try t.expectEqualStrings("main", second.branch);
    try t.expect(second.rebase);
    tester.frame(view);
    try t.expect(fixture.state.review == null);

    // While pulling, only Cancel shows; the outcome replaces it afterwards.
    fixture.state.request = null;
    fixture.state.running = .pull;
    tester.frame(view);
    try tester.expectText("Pulling…");
    try t.expect(!tester.has("Pull"));
    fixture.state.running = null;
    fixture.state.outcome = .{ .pulled = .{ .remote = "origin", .kind = .merged, .files = 3 } };
    tester.frame(view);
    try tester.expectText("Merged 3 file changes from origin");
    fixture.state.outcome = .{ .pulled = .{ .remote = "origin", .kind = .fast_forward, .files = 1 } };
    tester.frame(view);
    try tester.expectText("Received 1 file change from origin");
    fixture.state.outcome = .{ .pulled = .{ .remote = "fork", .kind = .rebased } };
    tester.frame(view);
    try tester.expectText("Successfully rebased from fork");

    // Untrusted projects cannot pull.
    fixture.state = .{ .plan = &plan };
    fixture.trusted = false;
    tester.frame(view);
    try tester.click("Pull");
    tester.frame(view);
    try t.expect(fixture.state.review == null and fixture.state.request == null);
}
