const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const State = enum { off, group, on };
const Event = enum { start, stop, unknown };
const Context = struct {
    log: [80]u8 = undefined,
    len: usize = 0,
    code: u8 = 0,
    fn mark(ctx: *Context, c: u8) void {
        ctx.log[ctx.len] = c;
        ctx.len += 1;
    }
    fn expect(ctx: *Context, expected: []const u8) !void {
        try t.expectEqualStrings(expected, ctx.log[0..ctx.len]);
        ctx.len = 0;
    }
    fn read(ctx: *const Context) State {
        return if (ctx.code == 42) .on else .off;
    }
    fn write(ctx: *Context, value: State) void {
        ctx.code = if (value == .on) 42 else 0;
        ctx.mark('W');
    }
};
const M = fsm.StateMachine(State, Event, Context, .{});
fn action(comptime c: u8) M.Action {
    return struct {
        fn run(ctx: *Context, _: *const M.Transition) void {
            ctx.mark(c);
        }
    }.run;
}
fn life(comptime c: u8) M.LifecycleAction {
    return struct {
        fn run(ctx: *Context) void {
            ctx.mark(c);
        }
    }.run;
}
fn rejected(ctx: *Context, _: *const Event, result: fsm.FireResult) void {
    ctx.mark(if (result == .not_permitted) '?' else '!');
}
fn configure(d: *M.Definition) M.ConfigError!void {
    try d.substateOf(.on, .group);
    try d.permit(.off, .start, .on);
    try d.permit(.on, .stop, .off);
    try d.onActivate(.group, life('G'));
    try d.onActivate(.on, life('A'));
    try d.onActivate(.on, life('B'));
    try d.onDeactivate(.on, life('a'));
    try d.onDeactivate(.group, life('g'));
    try d.onExit(.off, action('x'));
    try d.onExit(.off, action('y'));
    try d.onEnter(.on, action('1'));
    try d.onEnterFrom(.on, .start, action('2'));
    try d.onEnterFrom(.on, .stop, action('!'));
    try d.onEnter(.on, action('1'));
    try d.onTransitioned(action('T'));
    try d.onTransitioned(action('U'));
    try d.onTransitioned(action('T'));
    try d.onTransitionCompleted(action('D'));
    try d.onUnhandledTrigger(rejected);
}
const rules = M.define(.off, configure);

test "multiple actions, external storage, lifecycle and unhandled overrides" {
    var ctx: Context = .{};
    var m = try M.initWithAccessors(&rules, &ctx, .{ .get = Context.read, .set = Context.write });
    var buf: [32]u8 = undefined;
    const saved = try m.snapshot(&buf);
    _ = try m.fire(.start);
    try ctx.expect("xyWUT121D");
    try t.expectEqual(42, ctx.code);
    try m.activate();
    try m.activate();
    try m.deactivate();
    try ctx.expect("GABGABag");
    try t.expectEqual(.not_permitted, try m.fire(.unknown));
    try ctx.expect("?");
    try m.restore(saved);
    try ctx.expect("W");
    try t.expectEqual(0, ctx.code);
    ctx.code = 42;
    try t.expect(m.isInState(.group));
}

test "subscription changes are isolated from shared definitions" {
    var ctx: Context = .{};
    var one = try M.init(&rules, &ctx);
    var two = try M.init(&rules, &ctx);
    one.callbacks.unregister(.transitioned, .{ .sync = action('U') });
    try one.callbacks.register(.completed, .{ .sync = action('E') });
    _ = try one.fire(.start);
    try ctx.expect("xyT121DE");
    one.callbacks.unregisterAll();
    _ = try one.fire(.stop);
    try ctx.expect("");
    _ = try two.fire(.start);
    try ctx.expect("xyUT121D");
}

test "bounded hook storage failure does not break the prior registration" {
    const Small = fsm.StateMachine(State, Event, Context, .{
        .max_hooks = 1,
        .check_reachability = false,
    });
    var d = Small.Definition.init(.on);
    try d.onActivate(.on, life('A'));
    try t.expectError(error.TableFull, d.onActivate(.on, life('B')));
    try d.seal();
    var ctx: Context = .{};
    var m = try Small.init(&d, &ctx);
    try m.activate();
    try ctx.expect("A");
}

test "dynamic action table preserves registration order when it grows" {
    const Dynamic = fsm.StateMachine(State, Event, Context, .{
        .mode = .dynamic,
        .check_reachability = false,
    });
    var d = Dynamic.Definition.initDynamic(.on, t.allocator);
    defer d.deinit();
    for (0..12) |_| {
        try d.onActivate(.on, life('X'));
        try d.onActivate(.on, life('Y'));
    }
    try d.seal();
    var ctx: Context = .{};
    var m = try Dynamic.init(&d, &ctx);
    try m.activate();
    try ctx.expect("XYXYXYXYXYXYXYXYXYXYXYXY");
}
