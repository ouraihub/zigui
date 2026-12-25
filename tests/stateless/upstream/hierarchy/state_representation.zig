// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const State = enum { outside, parent, child };
const Event = enum { go };
const M = fsm.StateMachine(State, Event, Context, .{ .check_reachability = false });
const Context = struct {
    log: [12]u8 = undefined,
    len: usize = 0,
    from: ?State = null,
    to: ?State = null,
    event: ?Event = null,
    allow: bool = false,
    rejection: ?M.Diagnostics = null,
};
fn mark(comptime c: u8) M.Action {
    return struct {
        fn run(ctx: *Context, tr: *const M.Transition) void {
            ctx.log[ctx.len] = c;
            ctx.len += 1;
            ctx.from = tr.from;
            ctx.to = tr.to;
            ctx.event = tr.event.*;
        }
    }.run;
}
fn move(from: State, to: State, expected: []const u8) !void {
    var d = M.Definition.init(from);
    try d.substateOf(.child, .parent);
    try d.permit(from, .go, to);
    try d.onEnter(.parent, mark('P'));
    try d.onEnter(.child, mark('C'));
    try d.onExit(.parent, mark('p'));
    try d.onExit(.child, mark('c'));
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    _ = try m.fire(.go);
    try t.expectEqualStrings(expected, ctx.log[0..ctx.len]);
    try t.expectEqual(from, ctx.from.?);
    try t.expectEqual(to, ctx.to.?);
    try t.expectEqual(.go, ctx.event.?);
}
test "StateRepresentationFixture.UponEntering_EnteringActionsExecuted" {
    try move(.outside, .parent, "P");
}
test "StateRepresentationFixture.UponLeaving_EnteringActionsNotExecuted" {
    try move(.parent, .outside, "p");
}
test "StateRepresentationFixture.UponLeaving_LeavingActionsExecuted" {
    try move(.parent, .outside, "p");
}
test "StateRepresentationFixture.UponEntering_LeavingActionsNotExecuted" {
    try move(.outside, .parent, "P");
}
fn includes(container: State, state: State) !bool {
    var d = M.Definition.init(state);
    try d.substateOf(.child, .parent);
    try d.seal();
    var ctx: Context = .{};
    const m = try M.init(&d, &ctx);
    return m.isInState(container);
}
test "StateRepresentationFixture.IncludesUnderlyingState" {
    try t.expect(try includes(.parent, .parent));
}
test "StateRepresentationFixture.DoesNotIncludeUnrelatedState" {
    try t.expect(!try includes(.parent, .outside));
}
test "StateRepresentationFixture.IncludesSubstate" {
    try t.expect(try includes(.parent, .child));
}
test "StateRepresentationFixture.DoesNotIncludeSuperstate" {
    try t.expect(!try includes(.child, .parent));
}
test "StateRepresentationFixture.IsIncludedInUnderlyingState" {
    try t.expect(try includes(.child, .child));
}
test "StateRepresentationFixture.IsNotIncludedInUnrelatedState" {
    try t.expect(!try includes(.outside, .child));
}
test "StateRepresentationFixture.IsNotIncludedInSubstate" {
    try t.expect(!try includes(.child, .parent));
}
test "StateRepresentationFixture.IsIncludedInSuperstate" {
    try t.expect(try includes(.parent, .child));
}
test "StateRepresentationFixture.WhenTransitioningFromSubToSuperstate_SubstateEntryActionsExecuted" {
    try move(.parent, .child, "C");
}
test "StateRepresentationFixture.WhenTransitioningFromSubToSuperstate_SubstateExitActionsExecuted" {
    try move(.child, .parent, "c");
}
test "StateRepresentationFixture.WhenTransitioningToSuperFromSubstate_SuperEntryActionsNotExecuted" {
    try move(.child, .parent, "c");
}
test "StateRepresentationFixture.WhenTransitioningFromSuperToSubstate_SuperExitActionsNotExecuted" {
    try move(.parent, .child, "C");
}
test "StateRepresentationFixture.WhenEnteringSubstate_SuperEntryActionsExecuted" {
    try move(.outside, .child, "PC");
}
test "StateRepresentationFixture.WhenLeavingSubstate_SuperExitActionsExecuted" {
    try move(.child, .outside, "cp");
}
fn ordered(enter: bool) !void {
    var d = M.Definition.init(.outside);
    try d.permit(.outside, .go, .parent);
    if (enter) {
        try d.onEnter(.parent, mark('0'));
        try d.onEnter(.parent, mark('1'));
    } else {
        try d.onExit(.outside, mark('0'));
        try d.onExit(.outside, mark('1'));
    }
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    _ = try m.fire(.go);
    try t.expectEqualStrings("01", ctx.log[0..ctx.len]);
}
test "StateRepresentationFixture.EntryActionsExecuteInOrder" {
    try ordered(true);
}
test "StateRepresentationFixture.ExitActionsExecuteInOrder" {
    try ordered(false);
}
fn canHandle(state: State, ignored_in: ?State) !bool {
    var d = M.Definition.init(state);
    try d.substateOf(.child, .parent);
    if (ignored_in) |s| try d.ignore(s, .go);
    try d.seal();
    var ctx: Context = .{};
    const m = try M.init(&d, &ctx);
    return m.canFire(.go);
}
test "StateRepresentationFixture.WhenTransitionExists_TriggerCannotBeFired" {
    try t.expect(!try canHandle(.parent, null));
}
test "StateRepresentationFixture.WhenTransitionDoesNotExist_TriggerCanBeFired" {
    try t.expect(try canHandle(.parent, .parent));
}
test "StateRepresentationFixture.WhenTransitionExistsInSupersate_TriggerCanBeFired" {
    try t.expect(try canHandle(.child, .parent));
}
test "StateRepresentationFixture.WhenEnteringSubstate_SuperstateEntryActionsExecuteBeforeSubstate" {
    try move(.outside, .child, "PC");
}
test "StateRepresentationFixture.WhenExitingSubstate_SubstateEntryActionsExecuteBeforeSuperstate" {
    try move(.child, .outside, "cp");
}
fn check(ctx: *const Context, _: *const Event) bool {
    return ctx.allow;
}
fn guarded(state: State, allow: bool) !void {
    var d = M.Definition.init(state);
    try d.substateOf(.child, .parent);
    try d.permitIf(.parent, .go, .outside, check);
    try d.seal();
    var ctx: Context = .{ .allow = allow };
    var m = try M.init(&d, &ctx);
    try t.expectEqual(allow, try m.canFire(.go));
    if (allow) {
        try t.expectEqual(.ok, try m.fire(.go));
        try t.expectEqual(.outside, m.state());
    } else {
        try t.expectError(error.GuardRejected, m.fire(.go));
        try t.expectEqual(state, m.state());
    }
}
test "StateRepresentationFixture.WhenTransitionUnmetGuardConditions_TriggerCannotBeFired" {
    try guarded(.parent, false);
}
test "StateRepresentationFixture.WhenTransitioGuardConditionsMet_TriggerCanBeFired" {
    try guarded(.parent, true);
}
test "StateRepresentationFixture.WhenTransitionExistAndSuperstateUnmetGuardConditions_FireNotPossible" {
    try guarded(.parent, false);
    try guarded(.child, false);
}
test "StateRepresentationFixture.WhenTransitionExistSuperstateMetGuardConditions_CanBeFired" {
    try guarded(.parent, true);
    try guarded(.child, true);
}
fn unhandled(c: *Context, _: *const Event, reason: *const M.Diagnostics) void {
    c.rejection = reason.*;
}
fn rejection(multiple: bool) !void {
    const initial: State = if (multiple) .parent else .child;
    var d = M.Definition.init(initial);
    try d.substateOf(.child, .parent);
    if (multiple) {
        try d.addRule(.{
            .from = .parent,
            .trigger = .go,
            .effect = .reentry,
            .guards = &.{.{
                .condition = .{ .sync = check },
                .description = "PermitReentryIf guard failed",
            }},
        });
        try d.permitAll(initial, .go, .outside, &.{.{
            .condition = .{ .sync = check },
            .description = "PermitIf guard failed",
        }});
    } else try d.permitAll(initial, .go, .outside, &.{.{
        .condition = .{ .sync = check },
        .description = "Guard failed",
    }});
    try d.onUnhandledDetailed(unhandled);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    _ = try m.fire(.go);
    const labels = ctx.rejection.?.unmet().?;
    if (multiple) {
        try t.expectEqual(2, labels.len);
        try t.expectEqualStrings("PermitReentryIf guard failed", labels[0]);
        try t.expectEqualStrings("PermitIf guard failed", labels[1]);
    } else {
        try t.expectEqual(1, labels.len);
        try t.expectEqualStrings("Guard failed", labels[0]);
    }
    try t.expectEqual(initial, m.state());
}
test "StateRepresentationFixture.SetGuardDescriptionWhenSubstateGuardFails" {
    try rejection(false);
}
test "StateRepresentationFixture.AddAllGuardDescriptionsWhenMultipleGuardsFailForSameTrigger" {
    try rejection(true);
}
