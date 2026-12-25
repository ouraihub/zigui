const t = @import("std").testing;
const fsm = @import("zigui_stateless");
const Event = union(enum) { score: i16, reset };
const State = enum { pending, passed, failed };
const Context = struct { threshold: i16 = 60, saved: ?i16 = null };
const M = fsm.StateMachine(State, Event, Context, .{});

fn passes(ctx: *const Context, e: *const Event) bool {
    return e.score >= ctx.threshold;
}
fn fails(_: *const Context, e: *const Event) bool {
    return e.score >= 0 and e.score < 60;
}
fn save(ctx: *Context, tr: *const M.Transition) void {
    ctx.saved = tr.event.score;
}
fn configure(d: *M.Definition) M.ConfigError!void {
    try d.permitIf(.pending, .score, .passed, passes);
    try d.permitIf(.pending, .score, .failed, fails);
    try d.onEnter(.passed, save);
    try d.onEnter(.failed, save);
    try d.permit(.passed, .reset, .pending);
    try d.permit(.failed, .reset, .pending);
}
const rules = M.define(.pending, configure);

test "payload filtering, zero matches and one matching destination" {
    var ctx: Context = .{};
    var m = try M.init(&rules, &ctx);
    var buf: [2]Event = undefined;
    const inputs = [_]Event{ .reset, .{ .score = 50 }, .{ .score = -1 }, .{ .score = 60 } };
    const allowed = try m.permittedEvents(&inputs, &buf);
    try t.expectEqual(2, allowed.len);
    try t.expectEqual(50, allowed[0].score);
    try t.expectEqual(60, allowed[1].score);
    try t.expectError(error.GuardRejected, m.fire(.{ .score = -1 }));
    try t.expectEqual(.guard_rejected, try m.tryFire(.{ .score = -1 }));
    try t.expectEqual(.pending, m.state());
    try t.expect(ctx.saved == null);
    try t.expectEqual(.ok, try m.fire(.{ .score = 60 }));
    try t.expectEqual(.passed, m.state());
    try t.expectEqual(60, ctx.saved.?);
    _ = try m.fire(.reset);
    _ = try m.fire(.{ .score = 59 });
    try t.expectEqual(.failed, m.state());
    try t.expectEqual(59, ctx.saved.?);
}

test "ambiguous guard is not decided by insertion order, even during queries" {
    var ctx: Context = .{ .threshold = 50 };
    var m = try M.init(&rules, &ctx);
    const e: Event = .{ .score = 55 };
    var buf: [1]Event = undefined;
    try t.expectError(error.AmbiguousTransition, m.canFire(e));
    try t.expectError(error.AmbiguousTransition, m.permittedEvents(&.{e}, &buf));
    try t.expectError(error.AmbiguousTransition, m.fire(e));
    try t.expectEqual(.pending, m.state());
    try t.expect(ctx.saved == null);
    ctx.threshold = 60;
    var task = m.fireAsync(t.io, e);
    try t.expectEqual(.ok, try task.await(t.io));
    try t.expectEqual(.failed, m.state());
    try t.expectEqual(55, ctx.saved.?);
}
