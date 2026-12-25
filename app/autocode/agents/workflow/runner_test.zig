const std = @import("std");
const t = std.testing;
const events = @import("autocode_agent_events");
const managed = @import("../execution/managed.zig");
const plan = @import("plan.zig");
const runner = @import("runner.zig");

const Policy = struct {
    checks: usize = 0,
    revoke: ?usize = null,
    fn authorize(ctx: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.checks += 1;
        if (self.revoke == self.checks) return error.WorkspaceNotTrusted;
    }
    fn native(_: *anyopaque, _: events.Backend) !?managed.Selection {
        return null;
    }
    fn unexpectedRoute(_: *anyopaque, _: u32) void {
        unreachable;
    }
};

fn run(policy: *Policy, schedule: *plan.Schedule, arena: std.mem.Allocator) !void {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const peer = try std.Io.Dir.cwd().realPathFileAlloc(t.io, @import("agent_test_options").peer, t.allocator);
    defer t.allocator.free(peer);
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    for ([_][]const u8{ "PI_EXECUTABLE", "DSH_EXECUTABLE", "OMP_EXECUTABLE" }) |key| try env.put(key, peer);
    try runner.execute(t.allocator, t.io, .{
        .root = root,
        .inode = (try tmp.dir.stat(t.io)).inode,
        .env = &env,
        .config = tmp.dir,
        .context = policy,
        .authorize = Policy.authorize,
        .route = Policy.native,
        .accepted = Policy.unexpectedRoute,
    }, schedule, arena);
}

const parallel = plan.Plan{ .concurrency = 2, .tasks = &.{
    .{ .id = "review", .backend = .omp, .prompt = "review", .depends_on = &.{ "right", "left" } },
    .{ .id = "left", .backend = .pi, .prompt = "中文 \xf0\x9f\x9a\x80" },
    .{ .id = "right", .backend = .dsh, .prompt = "中文 \xf0\x9f\x9a\x80" },
} };

test "agent plan executes parallel native turns, denies tools and joins by declared IDs" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var policy: Policy = .{};
    var s = try plan.Schedule.init(parallel);
    try run(&policy, &s, arena.allocator());
    for (s.rows[1..3]) |row| try t.expectEqualStrings("# Summary\n\nDenied.", row.text);
    try t.expectEqualStrings("reviewed", s.rows[0].text);
    try t.expectEqual(0, s.failed);
}

test "agent plan rechecks authorization before launching a second native worker" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var policy: Policy = .{ .revoke = 2 };
    var s = try plan.Schedule.init(parallel);
    try t.expectError(error.WorkspaceNotTrusted, run(&policy, &s, arena.allocator()));
    try t.expectEqual(2, policy.checks);
    try t.expectEqual(plan.Status.pending, s.rows[0].status);
}

test "agent plan drains a burst before terminal publication and isolates failed dependencies" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var policy: Policy = .{};
    var s = try plan.Schedule.init(.{ .concurrency = 2, .tasks = &.{
        .{ .id = "reject", .backend = .pi, .prompt = "fail plan task" },
        .{ .id = "blocked", .backend = .pi, .prompt = "never", .depends_on = &.{"reject"} },
        .{ .id = "live", .backend = .pi, .prompt = "burst plan task" },
    } });
    try run(&policy, &s, arena.allocator());
    try t.expectEqual(plan.Status.failed, s.rows[0].status);
    try t.expectEqual(plan.Status.blocked, s.rows[1].status);
    try t.expectEqual(plan.Status.completed, s.rows[2].status);
    const expected: [300]u8 = @splat('x');
    try t.expectEqualStrings(&expected, s.rows[2].text);
}
