// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const State = enum { A, B, C, D };
const states = [_]State{ .A, .B, .C, .D };
const Event = union(enum) { X: i32, Y: struct { i32, i32 }, Z: struct { i32, i32, i32 } };
const M = fsm.StateMachine(State, Event, i32, .{ .check_reachability = false });

fn Callback(comptime weight: i32) type {
    return struct {
        fn lifecycle(c: *i32) void {
            c.* += weight;
        }
        fn action(c: *i32, change: *const M.Transition) void {
            c.* += weight + @as(i32, @backingInt(change.to));
        }
        fn runLifecycle(c: *i32) fsm.CallbackError!void {
            lifecycle(c);
        }
        fn runAction(c: *i32, change: *const M.Transition) fsm.CallbackError!void {
            action(c, change);
        }
        fn lifecycleTask(c: *i32, io: std.Io) M.Task {
            return io.async(runLifecycle, .{c});
        }
        fn actionTask(c: *i32, change: *const M.Transition, io: std.Io) M.Task {
            return io.async(runAction, .{ c, change });
        }
    };
}

fn describe(
    d: *M.Definition,
    comptime s: State,
    comptime body: []const u8,
    comptime task: bool,
) !void {
    const name = "On" ++ body ++ (if (task) "Async" else "");
    switch (s) {
        .A => try d.describeHook(.{ .name = name }),
        .B => try d.describeHook(.{ .name = name, .description = "UserDescriptionB-" ++ body }),
        .C => {},
        .D => try d.describeHook(.{ .description = "UserDescriptionD-" ++ body }),
    }
}

fn checkName(
    method: M.Info.InvocationInfo,
    comptime s: State,
    comptime body: []const u8,
    comptime task: bool,
) !void {
    const prefix = if (comptime std.mem.eql(u8, body, "Permit")) "" else "On";
    const name = prefix ++ body ++ (if (task) "Async" else "");
    try t.expectEqualStrings(if (s == .A or s == .B) name else "Function", method.name.?);
    try t.expectEqualStrings(switch (s) {
        .A => name,
        .B => "UserDescriptionB-" ++ body,
        .C => "Function",
        .D => "UserDescriptionD-" ++ body,
    }, method.label());
    try t.expectEqual(task, method.is_async);
}

fn checkHook(
    info: M.Info,
    comptime s: State,
    phase: M.Info.Phase,
    comptime body: []const u8,
    comptime expected: anytype,
) !void {
    var actions = info.state(s).?.actions(phase);
    const action = actions.next().?;
    try t.expect(actions.next() == null);
    try t.expect(action.trigger() == null);
    if (@TypeOf(expected) == M.Operation) {
        try t.expectEqualDeep(expected, action.hook.callback.action);
    } else try t.expectEqualDeep(expected, action.hook.callback.lifecycle);
    try checkName(action.method(), s, body, expected == .task);
}

fn checkMethods(comptime task: bool, comptime lifecycle: bool) !void {
    const entry_name = if (lifecycle) "Entry" else "EntryTrans";
    const exit_name = if (lifecycle) "Exit" else "ExitTrans";
    var d = M.Definition.init(.A);
    inline for (states, 0..) |s, i| {
        const Start = Callback(i + 1);
        const Stop = Callback(-@as(i32, i + 1));
        if (lifecycle) {
            if (task)
                try d.onActivateAsync(s, Start.lifecycleTask)
            else
                try d.onActivate(s, Start.lifecycle);
            try describe(&d, s, "Activate", task);
            if (task)
                try d.onDeactivateAsync(s, Stop.lifecycleTask)
            else
                try d.onDeactivate(s, Stop.lifecycle);
            try describe(&d, s, "Deactivate", task);
        }
        if (task) try d.onEnterAsync(s, Start.actionTask) else try d.onEnter(s, Start.action);
        try describe(&d, s, entry_name, task);
        if (task) try d.onExitAsync(s, Stop.actionTask) else try d.onExit(s, Stop.action);
        try describe(&d, s, exit_name, task);
    }
    try d.seal();
    const info = d.getInfo();
    inline for (states, 0..) |s, i| {
        const Start = Callback(i + 1);
        const Stop = Callback(-@as(i32, i + 1));
        if (lifecycle) {
            const start: M.Lifecycle = if (task)
                .{ .task = Start.lifecycleTask }
            else
                .{ .sync = Start.lifecycle };
            const stop: M.Lifecycle = if (task)
                .{ .task = Stop.lifecycleTask }
            else
                .{ .sync = Stop.lifecycle };
            try checkHook(info, s, .activate, "Activate", start);
            try checkHook(info, s, .deactivate, "Deactivate", stop);
        } else {
            var activate = info.state(s).?.actions(.activate);
            var deactivate = info.state(s).?.actions(.deactivate);
            try t.expect(activate.next() == null and deactivate.next() == null);
        }
        const entry: M.Operation = if (task)
            .{ .task = Start.actionTask }
        else
            .{ .sync = Start.action };
        const exit: M.Operation = if (task)
            .{ .task = Stop.actionTask }
        else
            .{ .sync = Stop.action };
        try checkHook(info, s, .enter, entry_name, entry);
        try checkHook(info, s, .exit, exit_name, exit);
    }
}

fn checkEntryFrom() !void {
    const triggers = [_]M.Trigger{ .X, .Y, .X, .X, .Y, .Z };
    const suffixes = [_][]const u8{ "", "Trans", "Int", "IntTrans", "IntInt", "IntIntInt" };
    var d = M.Definition.init(.A);
    inline for (states) |s| {
        inline for (triggers, suffixes, 0..) |tag, suffix, i| {
            try d.onEnterFrom(s, tag, Callback(i + 1).action);
            try describe(&d, s, "Entry" ++ suffix, false);
        }
    }
    try d.seal();
    const info = d.getInfo();
    inline for (states) |s| {
        var entries = info.state(s).?.actions(.enter);
        inline for (triggers, suffixes, 0..) |tag, suffix, i| {
            const entry = entries.next().?;
            const trigger = entry.trigger().?;
            try t.expectEqual(tag, trigger.value);
            const types = trigger.parameterTypes();
            try t.expectEqual(switch (tag) {
                .X => 1,
                .Y => 2,
                .Z => 3,
            }, types.len);
            for (types) |arg| try t.expectEqualStrings("i32", arg);
            try checkName(entry.method(), s, "Entry" ++ suffix, false);
            const action: M.Action = Callback(i + 1).action;
            try t.expectEqual(action, entry.hook.callback.action.sync);
        }
        try t.expect(entries.next() == null);
    }
}

// CLR: Names are declared explicitly; Zig has one typed transition signature, not overloads.
test "ReflectionFixture.ReflectionMethodNames" {
    try checkMethods(false, true);
    try checkMethods(false, false);
    try checkEntryFrom();
}

// CLR: Async names are explicit; timing is inferred from the registered callback variant.
test "ReflectionFixture.ReflectionMethodNamesAsync" {
    try checkMethods(true, true);
    try checkMethods(true, false);
}

fn permit(_: *const i32, _: *const Event) bool {
    return true;
}
fn wrapper(c: *const i32, event: *const Event) bool {
    return permit(c, event);
}
fn next(_: *const i32, _: *const Event) State {
    return .D;
}
fn nextAsync(ctx: *const i32, event: *const Event, io: std.Io) M.SelectorTask {
    return io.async(struct {
        fn run(c: *const i32, e: *const Event) fsm.CallbackError!State {
            return next(c, e);
        }
    }.run, .{ ctx, event });
}

fn checkGuards(selector: ?M.Destination) !void {
    const targets = [_]State{ .B, .C, .B, .C };
    const guards = [_]M.GuardClause{
        .{ .condition = .{ .sync = permit }, .name = "Permit" },
        .{
            .condition = .{ .sync = permit },
            .name = "Permit",
            .description = "UserDescriptionB-Permit",
        },
        .{ .condition = .{ .sync = wrapper } },
        .{ .condition = .{ .sync = wrapper }, .description = "UserDescriptionD-Permit" },
    };
    var d = M.Definition.init(.A);
    for (states, targets, 0..) |s, target, i| {
        const clauses = guards[i..][0..1];
        if (selector) |pick| {
            try d.addRule(.{
                .from = s,
                .trigger = .X,
                .effect = .{ .dynamic = pick },
                .guards = clauses,
                .name = if (pick == .task) "Function" else "NextState",
            });
        } else try d.permitAll(s, .X, target, clauses);
    }
    try d.seal();
    const info = d.getInfo();
    inline for (states, targets, guards) |s, target, clause| {
        var transitions = info.state(s).?.transitions(.all);
        const edge = transitions.next().?;
        try t.expect(transitions.next() == null);
        try t.expectEqual(s, edge.rule.from);
        try t.expectEqual(.X, edge.trigger().value);
        try t.expectEqual(1, edge.guardCount());
        const guard = edge.guard(0);
        try t.expectEqual(clause.condition.sync, guard.condition.sync);
        try checkName(guard.method, s, "Permit", false);
        if (selector) |pick| {
            try t.expectEqualDeep(pick, edge.rule.effect.dynamic);
            const method = edge.method().?;
            try t.expectEqual(pick == .task, method.is_async);
            const name = if (pick == .task) "Function" else "NextState";
            try t.expectEqualStrings(name, method.label());
        } else try t.expectEqual(target, edge.destination().?);
    }
}

// CLR: Named guard metadata is explicit instead of extracted from a delegate.
test "ReflectionFixture.TransitionGuardNames" {
    try checkGuards(null);
    try checkGuards(.{ .sync = next });
}

// CLR: Guard names are explicit and timing remains independent of the async selector.
test "ReflectionFixture.TransitionGuardNamesAsync" {
    try checkGuards(null);
    try checkGuards(.{ .task = nextAsync });
}
