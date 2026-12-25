// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const fsm = @import("zigui_stateless");
const t = std.testing;
const State = enum { A, B };
const Trigger = enum { X, Y };
const M = fsm.StateMachine(State, Trigger, usize, .{ .check_reachability = false });

comptime {
    _ = @import("parameters.zig");
    _ = @import("methods.zig");
}

fn enter(ctx: *usize, _: *const M.Transition) void {
    ctx.* += 1;
}
fn exit(ctx: *usize, _: *const M.Transition) void {
    ctx.* += 2;
}
fn enterTask(ctx: *usize, tr: *const M.Transition, io: std.Io) M.Task {
    return io.async(struct {
        fn run(c: *usize, change: *const M.Transition) fsm.CallbackError!void {
            enter(c, change);
        }
    }.run, .{ ctx, tr });
}
fn allowed(_: *const usize, _: *const Trigger) bool {
    return true;
}
fn guardTask(ctx: *const usize, event: *const Trigger, io: std.Io) M.GuardTask {
    return io.async(struct {
        fn run(c: *const usize, e: *const Trigger) fsm.CallbackError!bool {
            return allowed(c, e);
        }
    }.run, .{ ctx, event });
}

fn count(iter: anytype) usize {
    var it = iter;
    var n: usize = 0;
    while (it.next() != null) n += 1;
    return n;
}

fn checkEntry(info: M.Info, expected: M.Operation) !void {
    try t.expectEqual(.A, info.initialState().value);
    try t.expectEqual(0, count(info.initialState().actions(.enter)));
    try t.expect(info.state(.A) == null);
    var states = info.states();
    const state = states.next().?;
    try t.expectEqual(.B, state.value);
    try t.expect(states.next() == null);
    var entries = state.actions(.enter);
    const entry = entries.next().?;
    try t.expect(entries.next() == null);
    try t.expectEqualStrings("X", entry.trigger().?.name());
    try t.expectEqual(expected == .task, entry.method().is_async);
    try t.expectEqualDeep(expected, entry.hook.callback.action);
}

test "GetInfoFixture.GetInfo_should_return_Entry_action_with_trigger_name" {
    var d = M.Definition.init(.A);
    try d.onEnterFrom(.B, .X, enter);
    try d.seal();
    try checkEntry(d.getInfo(), .{ .sync = enter });
}

test "GetInfoFixture.GetInfo_should_return_async_Entry_action_with_trigger_name" {
    var d = M.Definition.init(.A);
    try d.onEnterFromAsync(.B, .X, enterTask);
    try d.seal();
    try checkEntry(d.getInfo(), .{ .task = enterTask });
}

test "GetInfoFixture.GetInfo_should_include_async_Trigger" {
    var d = M.Definition.init(.A);
    try d.permitIfAsync(.A, .X, .B, guardTask);
    try d.seal();
    var ctx: usize = 0;
    const machine = try M.init(&d, &ctx);
    const info = machine.getInfo();
    var transitions = info.state(.A).?.transitions(.all);
    const edge = transitions.next().?;
    try t.expect(transitions.next() == null);
    try t.expectEqual(.X, edge.trigger().value);
    try t.expectEqual(1, edge.guardCount());
    try t.expect(edge.guard(0).method.is_async);
    try t.expectEqual(@as(M.AsyncGuard, guardTask), edge.guard(0).condition.task);
}

// DIFF: Unconfigured initial states return an empty iterator instead of a null collection.
test "StateInfoTests.StateInfo_transitions_should_default_to_empty" {
    const d = M.Definition.init(.A);
    const info = d.getInfo();
    try t.expectEqual(0, count(info.states()));
    var transitions = info.initialState().transitions(.all);
    try t.expect(transitions.next() == null);
    try checkRelationships();
}

fn checkRelationships() !void {
    const Hierarchy = fsm.StateMachine(enum { root, child, leaf, other, unused }, Trigger, void, .{
        .check_reachability = false,
    });
    var d = Hierarchy.Definition.init(.root);
    try d.substateOf(.child, .root);
    try d.initialTransition(.root, .child);
    try d.substateOf(.leaf, .child);
    try d.configure(.other);
    try d.seal();
    const info = d.getInfo();
    try t.expectEqual(4, count(info.states()));
    try t.expect(info.state(.unused) == null);
    try t.expectEqual(0, count(info.state(.other).?.transitions(.all)));
    const root = info.initialState();
    try t.expectEqual(.child, root.initialChild().?);
    var children = root.substates();
    const child = children.next().?;
    try t.expect(children.next() == null);
    try t.expectEqual(.child, child.value);
    try t.expectEqual(.root, child.superstate().?);
    try t.expectEqual(null, child.initialChild());
    var leaves = child.substates();
    try t.expectEqual(.leaf, leaves.next().?.value);
    try t.expect(leaves.next() == null);
}

fn checkFlat(
    comptime Machine: type,
    info: Machine.Info,
    n: usize,
    fixed_count: usize,
    dynamic_count: usize,
    ignored: usize,
) !void {
    try t.expect(Machine.Info.State == Machine.State);
    try t.expect(Machine.Info.Trigger == Machine.Trigger);
    try t.expectEqual(.A, info.initialState().value);
    try t.expectEqual(n, count(info.states()));
    var states = info.states();
    while (states.next()) |state| {
        try t.expectEqual(null, state.superstate());
        try t.expectEqual(0, count(state.substates()));
        try t.expectEqual(0, count(state.actions(.enter)));
        try t.expectEqual(0, count(state.actions(.exit)));
        if (state.value != .A) {
            try t.expectEqual(0, count(state.transitions(.all)));
            try t.expectEqual(0, count(state.transitions(.ignored)));
        }
    }
    const source = info.state(.A).?;
    try t.expect(@TypeOf(source.value) == Machine.State);
    try t.expectEqual(.A, source.value);
    try t.expectEqual(fixed_count, count(source.transitions(.fixed)));
    try t.expectEqual(dynamic_count, count(source.transitions(.dynamic)));
    try t.expectEqual(ignored, count(source.transitions(.ignored)));
    try t.expectEqual(fixed_count + dynamic_count, count(source.transitions(.all)));
    var transitions = source.transitions(.all);
    while (transitions.next()) |edge| {
        try t.expectEqual(.A, edge.rule.from);
        try t.expect(@TypeOf(edge.trigger().value) == Machine.Trigger);
    }
}

fn fixed(clause: ?M.GuardClause, label: ?[]const u8) !void {
    var d = M.Definition.init(.A);
    if (clause) |*g| try d.permitAll(.A, .X, .B, g[0..1]) else try d.permit(.A, .X, .B);
    try d.seal();
    const info = d.getInfo();
    try checkFlat(M, info, 2, 1, 0, 0);
    var transitions = info.state(.A).?.transitions(.fixed);
    const edge = transitions.next().?;
    try t.expectEqual(.X, edge.trigger().value);
    try t.expectEqual(0, edge.trigger().parameterTypes().len);
    try t.expect(@TypeOf(edge.destination().?) == State);
    try t.expectEqual(.B, edge.destination().?);
    try t.expect(edge.method() == null);
    if (clause) |g| {
        try t.expectEqual(1, edge.guardCount());
        const guard = edge.guard(0);
        try t.expectEqual(g.condition.sync, guard.condition.sync);
        try t.expect(!guard.method.is_async);
        try t.expectEqualStrings(g.name, guard.method.name.?);
        try t.expectEqualStrings(label.?, guard.method.label());
    } else try t.expectEqual(0, edge.guardCount());
}

test "ReflectionFixture.SimpleTransition_Binding" {
    try fixed(null, null);
}

test "ReflectionFixture.TwoSimpleTransitions_Binding" {
    const Multi = fsm.StateMachine(enum { A, B, C }, Trigger, void, .{});
    var d = Multi.Definition.init(.A);
    try d.permit(.A, .X, .B);
    try d.permit(.A, .Y, .C);
    try d.seal();
    const info = d.getInfo();
    try checkFlat(Multi, info, 3, 2, 0, 0);
    var transitions = info.state(.A).?.transitions(.fixed);
    for ([_]Trigger{ .X, .Y }, [_]Multi.State{ .B, .C }) |tag, dest| {
        const edge = transitions.next().?;
        try t.expectEqual(tag, edge.trigger().value);
        try t.expectEqual(dest, edge.destination().?);
        try t.expectEqual(0, edge.guardCount());
    }
}

const localGuard = struct {
    fn check(c: *const usize, e: *const Trigger) bool {
        return allowed(c, e);
    }
}.check;

test "ReflectionFixture.WhenDiscriminatedByAnonymousGuard_Binding" {
    try fixed(.{ .condition = .{ .sync = localGuard } }, "Function");
}

test "ReflectionFixture.WhenDiscriminatedByAnonymousGuardWithDescription_Binding" {
    try fixed(.{
        .condition = .{ .sync = localGuard },
        .description = "description",
    }, "description");
}

// CLR: Zig function pointers require an explicit method name rather than delegate reflection.
test "ReflectionFixture.WhenDiscriminatedByNamedDelegate_Binding" {
    try fixed(.{ .condition = .{ .sync = allowed }, .name = "IsTrue" }, "IsTrue");
}

test "ReflectionFixture.WhenDiscriminatedByNamedDelegateWithDescription_Binding" {
    try fixed(.{
        .condition = .{ .sync = allowed },
        .name = "IsTrue",
        .description = "description",
    }, "description");
}

const Param = fsm.StateMachine(enum { A, B, C }, union(enum) { X: i32 }, usize, .{});
fn choose(_: *const usize, _: *const Trigger) State {
    return .B;
}
fn chooseParam(_: *const usize, e: *const Param.Input) Param.State {
    return if (e.X == 1) .B else .C;
}
fn asyncSelector(comptime Machine: type, comptime pick: Machine.Selector) Machine.AsyncSelector {
    return struct {
        fn start(c: *const usize, e: *const Machine.Input, io: std.Io) Machine.SelectorTask {
            return io.async(run, .{ c, e });
        }
        fn run(c: *const usize, e: *const Machine.Input) fsm.CallbackError!Machine.State {
            return pick(c, e);
        }
    }.start;
}

fn dynamic(comptime Machine: type, dest: Machine.Destination) !void {
    var d = Machine.Definition.init(.A);
    switch (dest) {
        .sync => |pick| try d.permitDynamic(.A, .X, pick),
        .task => |pick| try d.permitDynamicAsync(.A, .X, pick),
    }
    try d.seal();
    const info = d.getInfo();
    try checkFlat(Machine, info, 1, 0, 1, 0);
    var transitions = info.state(.A).?.transitions(.dynamic);
    const edge = transitions.next().?;
    try t.expectEqual(.X, edge.trigger().value);
    try t.expectEqual(0, edge.guardCount());
    try t.expectEqual(null, edge.destination());
    try t.expectEqual(0, edge.possibleDestinations().len);
    try t.expectEqualDeep(dest, edge.rule.effect.dynamic);
    try t.expectEqual(dest == .task, edge.method().?.is_async);
    const params = edge.trigger().parameterTypes();
    if (Machine == Param) {
        try t.expect(Machine.Info.TriggerInfo.payloadType(.X) == i32);
        try t.expectEqual(1, params.len);
        try t.expectEqualStrings("i32", params[0]);
    } else try t.expectEqual(0, params.len);
    var ctx: usize = 0;
    for (1..3) |i| {
        var machine = try Machine.init(&d, &ctx);
        const event: Machine.Input = if (Machine == M) .X else .{ .X = @intCast(i) };
        var result = machine.fireAsync(t.io, event);
        _ = try result.await(t.io);
        if (Machine == Param and i == 2) {
            try t.expectEqual(.C, machine.state());
        } else try t.expectEqual(.B, machine.state());
    }
}

test "ReflectionFixture.DestinationStateIsDynamic_Binding" {
    try dynamic(M, .{ .sync = choose });
    try checkHints();
}

fn checkHints() !void {
    var d = M.Definition.init(.A);
    try d.permitDynamic(.A, .X, choose);
    const hints = [_]M.PossibleDestination{.{ .state = .B, .criterion = "ready" }};
    try d.describeRule(.{ .name = "choose", .description = "route", .destinations = &hints });
    try d.seal();
    const info = d.getInfo();
    try checkFlat(M, info, 2, 0, 1, 0);
    var transitions = info.initialState().transitions(.dynamic);
    const edge = transitions.next().?;
    const method = edge.method().?;
    try t.expectEqualStrings("choose", method.name.?);
    try t.expectEqualStrings("route", method.label());
    const targets = edge.possibleDestinations();
    try t.expectEqual(1, targets.len);
    try t.expect(targets.ptr == hints[0..].ptr);
    try t.expectEqual(.B, targets[0].state);
    try t.expectEqualStrings("ready", targets[0].criterion);
}

test "ReflectionFixture.DestinationStateIsDynamicAsync_Binding" {
    try dynamic(M, .{ .task = asyncSelector(M, choose) });
}

test "ReflectionFixture.DestinationStateIsCalculatedBasedOnTriggerParameters_Binding" {
    try dynamic(Param, .{ .sync = chooseParam });
}

test "ReflectionFixture.DestinationStateIsCalculatedBasedOnTriggerParameters_BindingAsync" {
    try dynamic(Param, .{ .task = asyncSelector(Param, chooseParam) });
}

fn actionBinding(is_entry: bool, action: M.Action, name: []const u8) !void {
    var d = M.Definition.init(.A);
    if (is_entry) try d.onEnter(.A, action) else try d.onExit(.A, action);
    try d.describeHook(.{ .name = name, .description = if (is_entry) "enteredA" else "exitA" });
    try d.seal();
    const info = d.getInfo();
    try t.expect(M.Info.State == State);
    try t.expectEqual(1, count(info.states()));
    const state = info.state(.A).?;
    try t.expectEqual(.A, state.value);
    try t.expectEqual(null, state.superstate());
    try t.expectEqual(0, count(state.substates()));
    try t.expectEqual(0, count(state.actions(if (is_entry) .exit else .enter)));
    try t.expectEqual(0, count(state.transitions(.fixed)));
    try t.expectEqual(0, count(state.transitions(.dynamic)));
    try t.expectEqual(0, count(state.transitions(.ignored)));
    var actions = state.actions(if (is_entry) .enter else .exit);
    const item = actions.next().?;
    try t.expect(actions.next() == null);
    try t.expect(item.trigger() == null);
    try t.expectEqual(action, item.hook.callback.action.sync);
    try t.expectEqualStrings(name, item.method().name.?);
    try t.expectEqualStrings(if (is_entry) "enteredA" else "exitA", item.method().label());
}

test "ReflectionFixture.OnEntryWithAnonymousActionAndDescription_Binding" {
    try actionBinding(true, struct {
        fn run(c: *usize, tr: *const M.Transition) void {
            enter(c, tr);
        }
    }.run, "Function");
}

test "ReflectionFixture.OnEntryWithNamedDelegateActionAndDescription_Binding" {
    try actionBinding(true, enter, "OnEntry");
}

test "ReflectionFixture.OnExitWithAnonymousActionAndDescription_Binding" {
    try actionBinding(false, struct {
        fn run(c: *usize, tr: *const M.Transition) void {
            exit(c, tr);
        }
    }.run, "Function");
}

test "ReflectionFixture.OnExitWithNamedDelegateActionAndDescription_Binding" {
    try actionBinding(false, exit, "OnExit");
}

test "ReflectionFixture.TransitionWithIgnore_Binding" {
    var d = M.Definition.init(.A);
    try d.ignore(.A, .Y);
    try d.permit(.A, .X, .B);
    try d.seal();
    const info = d.getInfo();
    try checkFlat(M, info, 2, 1, 0, 1);
    const state = info.state(.A).?;
    var ignored = state.transitions(.ignored);
    const ignore = ignored.next().?;
    try t.expectEqual(.Y, ignore.trigger().value);
    try t.expectEqual(.ignore, ignore.kind());
    var fixed_edges = state.transitions(.fixed);
    const edge = fixed_edges.next().?;
    try t.expectEqual(.X, edge.trigger().value);
    try t.expectEqual(.B, edge.destination().?);
    try t.expectEqual(0, edge.guardCount());
    try checkSelfTransitions();
}

fn checkSelfTransitions() !void {
    var d = M.Definition.init(.A);
    try d.addRule(.{
        .from = .A,
        .trigger = .X,
        .effect = .{ .internal = .{ .task = enterTask } },
        .guards = &.{
            .{ .condition = .{ .sync = allowed }, .name = "allowed" },
            .{ .condition = .{ .task = guardTask }, .description = "ready" },
        },
    });
    try d.describeRule(.{ .name = "enterTask", .description = "update" });
    try d.permitReentry(.A, .Y);
    try d.seal();
    const info = d.getInfo();
    try checkFlat(M, info, 1, 2, 0, 0);
    var edges = info.initialState().transitions(.fixed);
    const internal = edges.next().?;
    try t.expectEqual(.internal, internal.kind());
    try t.expectEqual(.A, internal.destination().?);
    try t.expect(internal.method().?.is_async);
    try t.expectEqualStrings("update", internal.method().?.label());
    try t.expectEqual(2, internal.guardCount());
    try t.expect(!internal.guard(0).method.is_async);
    try t.expectEqualStrings("allowed", internal.guard(0).method.label());
    try t.expect(internal.guard(1).method.is_async);
    try t.expectEqualStrings("ready", internal.guard(1).method.label());
    const reentry = edges.next().?;
    try t.expectEqual(.reentry, reentry.kind());
    try t.expectEqual(.A, reentry.destination().?);
    try t.expect(reentry.method() == null);
}

test "ReflectionFixture.InvocationInfo_Description_Property_When_Method_Name_Is_Null_Returns_String_Literal_Null" {
    const missing: M.Info.InvocationInfo = .{};
    try t.expectEqualStrings("<null>", missing.label());
    var d = M.Definition.init(.A);
    try d.onEnter(.A, enter);
    try d.seal();
    var entries = d.getInfo().initialState().actions(.enter);
    const entry = entries.next().?;
    try t.expectEqualStrings("Function", entry.method().label());
    try t.expectEqual(@as(M.Action, enter), entry.hook.callback.action.sync);
    try t.expect(entry.trigger() == null);
}
