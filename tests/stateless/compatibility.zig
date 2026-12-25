const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const State = enum { a, b, c };
const Event = enum { go, missing };
const Ctx = struct { calls: *usize, open: bool = false };
const M = fsm.StateMachine(State, Event, Ctx, .{
    .max_guard_failures = 2,
    .check_reachability = false,
});
fn check(ctx: *const Ctx, _: *const Event) bool {
    ctx.calls.* += 1;
    return ctx.open;
}
fn later(ctx: *const Ctx, e: *const Event, _: std.Io) M.GuardTask {
    return .{ .any_future = null, .result = check(ctx, e) };
}

test "all guards run once, descriptions deduplicate, overflow is visible and reports reset" {
    var d = M.Definition.init(.a);
    try d.permitAll(.a, .go, .b, &.{
        .{ .condition = .{ .sync = check }, .name = "first" },
        .{ .condition = .{ .sync = check }, .name = "first" },
        .{ .condition = .{ .task = later }, .name = "second", .description = "overridden" },
        .{ .condition = .{ .sync = check }, .name = "third" },
    });
    try d.seal();
    var calls: usize = 0;
    var ctx: Ctx = .{ .calls = &calls };
    var m = try M.init(&d, &ctx);
    var report: M.Diagnostics = undefined;
    var query = m.canFireDetailedAsync(t.io, .go, &report);
    try t.expect(!try query.await(t.io));
    try t.expect(report.truncated);
    const failed = report.unmet().?;
    try t.expectEqual(2, failed.len);
    try t.expectEqualStrings("first", failed[0]);
    try t.expectEqualStrings("overridden", failed[1]);
    try t.expectEqual(4, calls);
    try t.expect(m.lastRejection() == null);
    try t.expectError(error.UnhandledTrigger, m.fire(.missing));
    try t.expect(m.lastRejection().?.unmet() == null);
    ctx.open = true;
    var result = m.fireAsync(t.io, .go);
    try t.expectEqual(.ok, try result.await(t.io));
    try t.expectEqual(8, calls);
    try t.expect(m.lastRejection() == null);
}

test "an open sync handler wins over multiple open async handlers after evaluating all" {
    var d = M.Definition.init(.a);
    try d.permitIfAsync(.a, .go, .c, later);
    try d.permitIf(.a, .go, .b, check);
    try d.permitIfAsync(.a, .go, .c, later);
    try d.seal();
    var calls: usize = 0;
    var ctx: Ctx = .{ .calls = &calls, .open = true };
    var m = try M.init(&d, &ctx);
    var result = m.fireAsync(t.io, .go);
    try t.expectEqual(.ok, try result.await(t.io));
    try t.expectEqual(.b, m.state());
    try t.expectEqual(3, calls);
}

test "reject empty or conflicting clauses, invalid hints and post-seal metadata changes" {
    var d = M.Definition.init(.a);
    try t.expectError(error.MissingHook, d.describeHook(.{}));
    try t.expectError(error.MissingRule, d.describeRule(.{}));
    try t.expectError(error.InvalidRule, d.permitAll(.a, .go, .b, &.{}));
    try t.expectError(error.InvalidRule, d.addRule(.{
        .from = .a,
        .trigger = .go,
        .effect = .ignore,
        .guard = .{ .sync = check },
        .guards = &.{.{ .condition = .{ .sync = check } }},
    }));
    try d.permit(.a, .go, .b);
    try t.expectError(error.InvalidRule, d.describeRule(.{ .destinations = &.{.{ .state = .c }} }));
    try d.seal();
    try t.expectError(error.Frozen, d.configure(.c));
    try t.expectError(error.Frozen, d.describeRule(.{ .name = "late" }));
    try t.expect(d.getInfo().state(.c) == null);
}

test "Mermaid long aliases do not truncate and a short writer propagates failure" {
    const S = enum { @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 a b c d", b };
    const L = fsm.StateMachine(S, Event, void, .{});
    const first = std.enums.values(S)[0];
    var d = L.Definition.init(first);
    try d.permit(first, .go, .b);
    try d.seal();
    var buf: [512]u8 = undefined;
    var small = std.Io.Writer.fixed(buf[0..12]);
    try t.expectError(error.WriteFailed, d.writeMermaid(&small, null));
    var w = std.Io.Writer.fixed(&buf);
    try d.writeMermaid(&w, .TB);
    const name = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcd";
    try t.expect(std.mem.endsWith(u8, w.buffered(), "[*] --> " ++ name));
}

test "explicit sync call joins pending failures, preserves commit boundary and is reusable" {
    const StateTag = enum { a, b };
    const C = struct {
        const Self = @This();
        const Machine = fsm.StateMachine(StateTag, Event, Self, .{});
        gate: *std.Io.Event,
        fail: bool = true,
        fn pick(ctx: *const Self, _: *const Event, io: std.Io) Machine.SelectorTask {
            if (!ctx.fail) return .{ .any_future = null, .result = .b };
            return io.concurrent(run, .{ ctx.gate, io }) catch
                return .{ .any_future = null, .result = error.CallbackFailed };
        }
        fn run(gate: *std.Io.Event, io: std.Io) fsm.CallbackError!StateTag {
            try gate.wait(io);
            return error.CallbackFailed;
        }
    };
    var gate: std.Io.Event = .unset;
    var ctx: C = .{ .gate = &gate };
    var d = C.Machine.Definition.init(.a);
    try d.permitDynamicAsync(.a, .go, C.pick);
    try d.seal();
    var m = try C.Machine.init(&d, &ctx);
    var call: C.Machine.SyncCall = .{};
    const initial = try call.start(&m, t.io, .go);
    const nested = call.start(&m, t.io, .go);
    gate.set(t.io);
    try t.expectError(error.CallbackFailed, call.finish());
    try t.expectError(error.Reentrant, nested);
    try t.expect(initial == null);
    try t.expectEqual(.a, m.state());
    ctx.fail = false;
    try t.expectEqual(.ok, (try call.start(&m, t.io, .go)).?);
    try t.expectEqual(.b, m.state());
}

test "decision and start node names cannot merge with real states" {
    const S = enum { init, Decision1 };
    const X = fsm.StateMachine(S, Event, void, .{});
    var d = X.Definition.init(.init);
    try d.permitDynamic(.init, .go, struct {
        fn choose(_: *const void, _: *const Event) S {
            return .Decision1;
        }
    }.choose);
    try d.describeRule(.{ .destinations = &.{.{ .state = .Decision1, .criterion = "ok" }} });
    try d.seal();
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try d.writeDot(&w);
    try t.expect(std.mem.find(u8, w.buffered(), "init_1 -> \"init\"") != null);
    try t.expect(std.mem.find(u8, w.buffered(), "\"Decision2\" -> \"Decision1\"") != null);
    w = .fixed(&buf);
    try d.writeMermaid(&w, null);
    try t.expect(std.mem.find(u8, w.buffered(), "Decision2 --> Decision1 : go [ok]") != null);
}
