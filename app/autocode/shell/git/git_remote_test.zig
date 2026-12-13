const std = @import("std");
const ui = @import("zigui_ui");
const Plan = @import("autocode_project_contract").git_remote.Plan;
const State = @import("git_remote.zig").State;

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
    plan.tracking = .unpublished;
    var fixture: Fixture = .{ .state = .{ .plan = &plan } };
    defer fixture.state.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 800, .h = 600 } });
    defer tester.deinit();
    const view = ui.View.init(&fixture, Fixture.draw);
    tester.frame(view);
    try tester.expectText("Publish");
    plan.tracking = .gone;
    tester.frame(view);
    try tester.expectText("Republish");
    plan.tracking = .{ .tracked = .{ .ahead = &.{@splat(1)} } };
    tester.frame(view);
    try tester.expectText("↑1 Push");
    plan.tracking = .{ .tracked = .{ .ahead = &.{@splat(1)}, .behind = 2 } };
    tester.frame(view);
    try tester.expectText("↓2 ↑1 Pull");
    plan.tracking = .{ .tracked = .{} };
    tester.frame(view);
    try tester.expectText("Fetch");
    try tester.click("Remote Actions");
    try tester.click("Force Push");
    tester.frame(view);
    // pushRemote wins; a remote other than the upstream's sets the upstream.
    try tester.expectText("Branch: main → fork/main");
    try tester.expectText("Sets this remote branch as the upstream.");
    try tester.click("origin  ·  https://example.test/a.git");
    tester.frame(view);
    try tester.expectText("Branch: main → origin/trunk");
    try tester.click("Confirm Push");
    const push = fixture.state.request.?.push;
    try t.expectEqualStrings("origin", push.remote);
    try t.expectEqualStrings("trunk", push.remote_branch);
    try t.expect(push.force_with_lease and !push.set_upstream);
    tester.frame(view);
    try t.expect(fixture.state.review == null);

    // Fetch From still offers all remotes.
    fixture.state.request = null;
    try tester.click("Remote Actions");
    try tester.click("Fetch From");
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
    try t.expect(!tester.has("Remote Actions"));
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
        .tracking = .{ .tracked = .{ .behind = 1 } },
        .fetch_refs = &.{.{ .remote = "fork", .spec = "+refs/heads/*:refs/remotes/fork/*" }},
    };
    defer plan.deinit();
    var fixture: Fixture = .{ .state = .{ .plan = &plan, .branches = &.{.{ .name = "fork/topic", .ref = "refs/remotes/fork/topic", .oid = @splat(1), .current = false }} } };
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

    // Pull From can select a different remote branch instead of guessing the local name.
    fixture.state.request = null;
    tester.frame(view);
    try tester.click("Remote Actions");
    try tester.click("Pull From");
    tester.frame(view);
    try tester.click("fork  ·  C:\\fork");
    tester.frame(view);
    try tester.click("Remote Branch");
    try tester.click("topic");
    tester.frame(view);
    try tester.expectText("Branch: main ← fork/topic");
    try tester.click("Pull (Rebase)");
    try tester.click("Confirm Pull");
    const second = fixture.state.request.?.pull;
    try t.expectEqualStrings("fork", second.remote);
    try t.expectEqualStrings("topic", second.branch);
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
    try t.expect(!tester.has("Pull"));
    try t.expect(fixture.state.review == null and fixture.state.request == null);
}
