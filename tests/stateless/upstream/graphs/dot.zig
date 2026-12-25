// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const fsm = @import("zigui_stateless");
const t = std.testing;
const g = @import("shared.zig");
const prefix = "digraph {\ncompound=true;\nnode [shape=Mrecord]\nrankdir=\"LR\"\n";
fn box(comptime s: []const u8, comptime details: []const u8) []const u8 {
    return "\"" ++ s ++ "\" [label=\"" ++ s ++ details ++ "\"];\n";
}
fn edge(comptime from: []const u8, comptime to: []const u8, comptime text: []const u8) []const u8 {
    return "\n\"" ++ from ++ "\" -> \"" ++ to ++ "\" [style=\"solid\", label=\"" ++ text ++ "\"];";
}
fn suffix(comptime s: []const u8) []const u8 {
    return "\n init [label=\"\", shape=point];\n init -> \"" ++ s ++ "\"[style = \"solid\"]\n}";
}
fn decision(comptime text: []const u8) []const u8 {
    return "\"Decision1\" [shape = \"diamond\", label = \"" ++ text ++ "\"];\n" ++
        edge("A", "Decision1", "X");
}
const a = box("A", "");
const b = box("B", "");
const c = box("C", "");
const x = edge("A", "B", "X");
const y = edge("A", "C", "Y");
fn expect(d: anytype, comptime initial: []const u8, comptime body: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try d.writeDot(&w);
    const expected = comptime prefix ++ body ++ suffix(initial);
    try t.expectEqualStrings(expected, w.buffered());
}
fn scenario(kind: g.Scenario, comptime body: []const u8) !void {
    const d = try g.definition(kind);
    try expect(&d, "A", body);
}
test "DotGraphFixture.SimpleTransition" {
    try scenario(.simple, a ++ b ++ x);
}
test "DotGraphFixture.SimpleTransitionWithEscaping" {
    const S = enum { @"\\state \"1\"", @"\\state \"2\"" };
    const T = enum { @"\\trigger \"1\"" };
    const M = fsm.StateMachine(S, T, void, .{});
    var d = M.Definition.init(.@"\\state \"1\"");
    try d.permit(.@"\\state \"1\"", .@"\\trigger \"1\"", .@"\\state \"2\"");
    try d.seal();
    const one = "\\\\state \\\"1\\\"";
    const two = "\\\\state \\\"2\\\"";
    try expect(&d, one, box(one, "") ++ box(two, "") ++ edge(one, two, "\\\\trigger \\\"1\\\""));
}
test "DotGraphFixture.TwoSimpleTransitions" {
    try scenario(.two, a ++ b ++ c ++ x ++ y);
}
test "DotGraphFixture.WhenDiscriminatedByAnonymousGuard" {
    try scenario(.anonymous, a ++ b ++ edge("A", "B", "X [Function]"));
}
test "DotGraphFixture.WhenDiscriminatedByAnonymousGuardWithDescription" {
    try scenario(.described, a ++ b ++ edge("A", "B", "X [description]"));
}
test "DotGraphFixture.WhenDiscriminatedByNamedDelegate" {
    try scenario(.named, a ++ b ++ edge("A", "B", "X [IsTrue]"));
}
test "DotGraphFixture.WhenDiscriminatedByNamedDelegateWithDescription" {
    try scenario(.overridden, a ++ b ++ edge("A", "B", "X [description]"));
}
test "DotGraphFixture.DestinationStateIsDynamic" {
    try scenario(.dynamic, a ++ decision("Function"));
}
test "DotGraphFixture.DestinationStateIsDynamicAsync" {
    try scenario(.dynamic_async, a ++ decision("Function"));
}
test "DotGraphFixture.DestinationStateIsCalculatedBasedOnTriggerParameters" {
    try scenario(.parameter, a ++ decision("Function"));
}
test "DotGraphFixture.DestinationStateIsCalculatedBasedOnTriggerParametersAsync" {
    try scenario(.parameter_async, a ++ decision("Function"));
}
fn hook(enter: bool, named: bool) !void {
    var d = g.M.Definition.init(.A);
    if (enter) try d.onEnter(.A, g.enter) else try d.onExit(.A, g.enter);
    try d.describeHook(.{
        .name = if (!named) "Function" else if (enter) "OnEntry" else "OnExit",
        .description = if (enter) "enteredA" else "exitA",
    });
    try d.seal();
    if (enter) {
        try expect(&d, "A", box("A", "|entry / enteredA"));
    } else try expect(&d, "A", box("A", "|exit / exitA"));
}
test "DotGraphFixture.OnEntryWithAnonymousActionAndDescription" {
    try hook(true, false);
}
test "DotGraphFixture.OnEntryWithNamedDelegateActionAndDescription" {
    try hook(true, true);
}
test "DotGraphFixture.OnExitWithAnonymousActionAndDescription" {
    try hook(false, false);
}
test "DotGraphFixture.OnExitWithNamedDelegateActionAndDescription" {
    try hook(false, true);
}
test "DotGraphFixture.TransitionWithIgnore" {
    try scenario(.ignore, a ++ b ++ x ++ edge("A", "A", "Y"));
}
test "DotGraphFixture.OnEntryWithTriggerParameter" {
    try scenario(.entry, box("A", "|entry / OnEntry") ++ b ++ c ++
        edge("A", "B", "X / BX") ++ edge("A", "C", "Y / TestEntryActionString [IsTriggerY]") ++
        edge("A", "B", "Z [IsTriggerZ]"));
}
test "DotGraphFixture.SpacedUmlWithSubstate" {
    const S = enum { @"State \"A\"", @"State \"B\"", @"State \"C\"", @"State \"D\"" };
    const T = enum { @"Trigger \"X\"", @"Trigger \"Y\"" };
    const M = fsm.StateMachine(S, T, usize, .{});
    const mark = struct {
        fn run(n: *usize, _: *const M.Transition) void {
            n.* += 1;
        }
    }.run;
    const s = std.enums.values(S);
    const triggers = std.enums.values(T);
    var d = M.Definition.init(s[0]);
    try d.permit(s[0], triggers[0], s[1]);
    try d.permit(s[0], triggers[1], s[2]);
    try d.onEnter(s[0], mark);
    try d.describeHook(.{ .description = "Enter \"A\"" });
    try d.onExit(s[0], mark);
    try d.describeHook(.{ .description = "Exit \"A\"" });
    try d.substateOf(s[1], s[3]);
    try d.substateOf(s[2], s[3]);
    try d.onEnter(s[3], mark);
    try d.describeHook(.{ .description = "Enter \"D\"" });
    try d.seal();
    const sa = "State \\\"A\\\"";
    const sb = "State \\\"B\\\"";
    const sc = "State \\\"C\\\"";
    const heading = "\nsubgraph \"clusterState \\\"D\\\"\"\n\t{\n" ++
        "\tlabel = \"State \\\"D\\\"\\n----------\\nentry / Enter \\\"D\\\"\"\n";
    try expect(&d, sa, heading ++ box(sb, "") ++ box(sc, "") ++ "}\n" ++
        box(sa, "|entry / Enter \\\"A\\\"\\nexit / Exit \\\"A\\\"") ++
        edge(sa, sb, "Trigger \\\"X\\\"") ++ edge(sa, sc, "Trigger \\\"Y\\\""));
}
test "DotGraphFixture.UmlWithSubstate" {
    try scenario(.group, "\nsubgraph \"clusterD\"\n\t{\n" ++
        "\tlabel = \"D\\n----------\\nentry / EnterD\"\n" ++ b ++ c ++ "}\n" ++
        box("A", "|entry / EnterA\\nexit / ExitA") ++ x ++ y);
}
const hints = edge("Decision1", "B", "X [ChoseB]") ++ edge("Decision1", "C", "X [ChoseC]");
test "DotGraphFixture.UmlWithDynamic" {
    try scenario(.hints, a ++ b ++ c ++ decision("DestinationSelector") ++ hints);
}
test "DotGraphFixture.UmlWithDynamicAsync" {
    try scenario(.hints_async, a ++ b ++ c ++ decision("Function") ++ hints);
}
test "DotGraphFixture.TransitionWithIgnoreAndEntry" {
    var d = g.M.Definition.init(.A);
    try d.onEnter(.A, g.enter);
    try d.describeHook(.{ .description = "DoEntry" });
    try d.ignore(.A, .Y);
    try d.permit(.A, .X, .B);
    try d.onEnter(.B, g.enter);
    try d.describeHook(.{ .description = "DoThisEntry" });
    try d.permitReentry(.B, .Z);
    try d.seal();
    try expect(&d, "A", box("A", "|entry / DoEntry") ++ box("B", "|entry / DoThisEntry") ++
        x ++ edge("A", "A", "Y") ++ edge("B", "B", "Z / DoThisEntry"));
}
test "DotGraphFixture.Internal_Transition_Does_Not_Show_Entry_Exit_Functions" {
    var d = g.M.Definition.init(.A);
    try d.onEnter(.A, g.enter);
    try d.describeHook(.{ .description = "DoEntry" });
    try d.onExit(.A, g.enter);
    try d.describeHook(.{ .description = "DoExit" });
    try d.internal(.A, .X, g.enter);
    try d.seal();
    try expect(&d, "A", box("A", "|entry / DoEntry\\nexit / DoExit") ++
        edge("A", "A", "X [Function]"));
}
test "DotGraphFixture.Initial_State_Not_Changed_After_Trigger_Fired" {
    const d = try g.definition(.simple);
    var ctx: usize = 0;
    var m = try g.M.init(&d, &ctx);
    _ = try m.fire(.{ .X = 0 });
    try t.expectEqual(.B, m.state());
    try expect(m.definition, "A", a ++ b ++ x);
}
fn reentry(comptime Event: type, comptime label: []const u8) !void {
    const M = fsm.StateMachine(enum { A, B }, Event, usize, .{});
    var d = M.Definition.init(.A);
    try d.permit(.A, .X, .B);
    try d.onEnterFrom(.B, .X, struct {
        fn run(n: *usize, _: *const M.Transition) void {
            n.* += 1;
        }
    }.run);
    try d.describeHook(.{ .description = label });
    try d.permitReentry(.B, .X);
    try d.seal();
    try expect(&d, "A", a ++ b ++ edge("A", "B", "X / " ++ label) ++
        edge("B", "B", "X / " ++ label));
}
test "DotGraphFixture.Reentrant_Transition_Shows_Entry_Action_When_Action_Is_Configured_With_OnEntryFrom" {
    try reentry(enum { X }, "OnEntry");
}
test "DotGraphFixture.Reentrant_Transition_Shows_Entry_Action_When_Action_Is_Configured_With_OnEntryFrom_And_Trigger_Has_Parameter" {
    try reentry(union(enum) { X: []const u8 }, "LogTrigger");
}
