// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const g = @import("shared.zig");
const Direction = fsm.MermaidDirection;
fn expect(d: anytype, dir: ?Direction, comptime body: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try d.writeMermaid(&w, dir);
    try t.expectEqualStrings("stateDiagram-v2\n" ++ body, w.buffered());
}
fn scenario(kind: g.Scenario, comptime body: []const u8) !void {
    const d = try g.definition(kind);
    try expect(&d, null, body ++ "[*] --> A");
}
const simple = "\tA --> B : X\n";
fn directed(dir: Direction, comptime code: []const u8) !void {
    const d = try g.definition(.simple);
    try expect(&d, dir, "\tdirection " ++ code ++ "\n" ++ simple ++ "[*] --> A");
}
test "MermaidGraphFixture.Format_InitialTransition_ShouldReturns" {
    try scenario(.empty, "");
}
test "MermaidGraphFixture.SimpleTransition" {
    try scenario(.simple, simple);
}
test "MermaidGraphFixture.SimpleTransition_LeftToRight" {
    try directed(.LR, "LR");
}
test "MermaidGraphFixture.SimpleTransition_WithDirection_IncludesDirectionCode#1" {
    try directed(.RL, "RL");
}
test "MermaidGraphFixture.SimpleTransition_WithDirection_IncludesDirectionCode#2" {
    try directed(.TB, "TB");
}
test "MermaidGraphFixture.SimpleTransition_WithDirection_IncludesDirectionCode#3" {
    try directed(.BT, "BT");
}
test "MermaidGraphFixture.Format_WithUnsupportedDirection_ThrowsArgumentOutOfRangeException" {
    try t.expectError(error.InvalidDirection, Direction.fromInt(999));
}
test "MermaidGraphFixture.TwoSimpleTransitions" {
    try scenario(.two, simple ++ "\tA --> C : Y\n");
}
test "MermaidGraphFixture.WhenDiscriminatedByAnonymousGuard" {
    try scenario(.anonymous, "\tA --> B : X [Function]\n");
}
test "MermaidGraphFixture.WhenDiscriminatedByAnonymousGuardWithDescription" {
    try scenario(.described, "\tA --> B : X [description]\n");
}
test "MermaidGraphFixture.WhenDiscriminatedByNamedDelegate" {
    try scenario(.named, "\tA --> B : X [IsTrue]\n");
}
test "MermaidGraphFixture.WhenDiscriminatedByNamedDelegateWithDescription" {
    try scenario(.overridden, "\tA --> B : X [description]\n");
}
const choice = "\tstate Decision1 <<choice>>\n\tA --> Decision1 : X\n";
test "MermaidGraphFixture.DestinationStateIsDynamic" {
    try scenario(.dynamic, choice);
}
test "MermaidGraphFixture.DestinationStateIsCalculatedBasedOnTriggerParameters" {
    try scenario(.parameter, choice);
}
test "MermaidGraphFixture.TransitionWithIgnore" {
    try scenario(.ignore, simple ++ "\tA --> A : Y\n");
}
test "MermaidGraphFixture.OnEntryWithTriggerParameter" {
    try scenario(.entry, "\tA --> B : X / BX\n" ++
        "\tA --> C : Y / TestEntryActionString [IsTriggerY]\n\tA --> B : Z [IsTriggerZ]\n");
}
test "MermaidGraphFixture.SpacedWithSubstate" {
    const S = enum { @"State A", @"State B", @"State C", @"State D" };
    const T = enum { @"Trigger X", @"Trigger Y" };
    const M = fsm.StateMachine(S, T, usize, .{});
    const mark = struct {
        fn run(count: *usize, _: *const M.Transition) void {
            count.* += 1;
        }
    }.run;
    var d = M.Definition.init(.@"State A");
    try d.permit(.@"State A", .@"Trigger X", .@"State B");
    try d.permit(.@"State A", .@"Trigger Y", .@"State C");
    try d.onEnter(.@"State A", mark);
    try d.describeHook(.{ .description = "Enter A" });
    try d.onExit(.@"State A", mark);
    try d.describeHook(.{ .description = "Exit A" });
    try d.substateOf(.@"State B", .@"State D");
    try d.substateOf(.@"State C", .@"State D");
    try d.onEnter(.@"State D", mark);
    try d.describeHook(.{ .description = "Enter D" });
    try d.seal();
    try expect(&d, null, "\tStateD : State D\n\tStateB : State B\n" ++
        "\tStateC : State C\n\tStateA : State A\n\tstate StateD {\n\t\tStateB\n\t\tStateC\n\t}\n" ++
        "\tStateA --> StateB : Trigger X\n\tStateA --> StateC : Trigger Y\n[*] --> StateA");
}
test "MermaidGraphFixture.WithSubstate" {
    try scenario(.group, "\tstate D {\n\t\tB\n\t\tC\n\t}\n" ++ simple ++ "\tA --> C : Y\n");
}
test "MermaidGraphFixture.StateNamesWithSpacesAreAliased" {
    const M = fsm.StateMachine(enum { @"A A", @"A  A", @"A   A", B }, enum { X }, void, .{
        .check_reachability = false,
    });
    var d = M.Definition.init(.@"A A");
    for (std.enums.values(M.State)[0..3]) |s| try d.permit(s, .X, .B);
    try d.seal();
    try expect(&d, null, "\tAA : A A\n\tAA_1 : A  A\n\tAA_2 : A   A\n" ++
        "\tAA --> B : X\n\tAA_1 --> B : X\n\tAA_2 --> B : X\n[*] --> AA");
}
test "MermaidGraphFixture.StateNamesWithColonsAreEscaped" {
    const M = fsm.StateMachine(enum { A, @"Done: ok" }, enum { X }, void, .{});
    var d = M.Definition.init(.A);
    try d.permit(.A, .X, .@"Done: ok");
    try d.seal();
    try expect(&d, null, "\tDoneok : Done#58; ok\n\tA --> Doneok : X\n[*] --> A");
}
fn names(comptime S: type, comptime expected: []const u8) !void {
    const M = fsm.StateMachine(S, enum { go }, void, .{});
    const states = std.enums.values(S);
    var d = M.Definition.init(states[0]);
    try d.permit(states[0], .go, states[1]);
    try d.seal();
    try expect(&d, null, expected);
}
fn aliased(comptime S: type, comptime alias: []const u8, comptime text: []const u8) !void {
    try names(S, "\t" ++ alias ++ " : " ++ text ++ "\n\t" ++ alias ++
        " --> B : go\n[*] --> " ++ alias);
}
test "MermaidGraphFixture.StateNameStartingWithHashIsAliased" {
    try aliased(enum { @"#A", B }, "A", "#35;A");
}
test "MermaidGraphFixture.StateNameMadeOnlyOfSyntaxCharactersUsesNonEmptyAlias#1" {
    try names(enum { @"%", StateAlias }, "\tStateAlias_1 : #37;\n" ++
        "\tStateAlias_1 --> StateAlias : go\n[*] --> StateAlias_1");
}
test "MermaidGraphFixture.StateNameMadeOnlyOfSyntaxCharactersUsesNonEmptyAlias#2" {
    try names(enum { @"%%", StateAlias }, "\tStateAlias_1 : #37;#37;\n" ++
        "\tStateAlias_1 --> StateAlias : go\n[*] --> StateAlias_1");
}
test "MermaidGraphFixture.StateNameMadeOnlyOfSyntaxCharactersUsesFallbackAlias" {
    try aliased(enum { @"%", B }, "StateAlias", "#37;");
}
test "MermaidGraphFixture.StateNamesMadeOnlyOfSyntaxCharactersGetDistinctFallbackAliases" {
    try names(enum { @"%", @"%%" }, "\tStateAlias : #37;\n\tStateAlias_1 : #37;#37;\n" ++
        "\tStateAlias --> StateAlias_1 : go\n[*] --> StateAlias");
}
test "MermaidGraphFixture.StateNameDifferingOnlyByHashDoesNotCollideWithExistingState" {
    try names(enum { @"C#", C }, "\tC_1 : C#35;\n\tC_1 --> C : go\n[*] --> C_1");
}
test "MermaidGraphFixture.StateNamesWithOtherSyntaxCharactersAreAliased#1" {
    try aliased(enum { @"a;b", B }, "ab", "a#59;b");
}
test "MermaidGraphFixture.StateNamesWithOtherSyntaxCharactersAreAliased#2" {
    try aliased(enum { @"a{b}", B }, "ab", "a{b}");
}
test "MermaidGraphFixture.StateNamesWithOtherSyntaxCharactersAreAliased#3" {
    try aliased(enum { @"a[1]", B }, "a1", "a[1]");
}
test "MermaidGraphFixture.StateNamesWithOtherSyntaxCharactersAreAliased#4" {
    try aliased(enum { @"a\"b\"", B }, "ab", "a\"b\"");
}
test "MermaidGraphFixture.StateNamesWithOtherSyntaxCharactersAreAliased#5" {
    try aliased(enum { @"a<b>", B }, "ab", "a#lt;b#gt;");
}
test "MermaidGraphFixture.StateNamesWithOtherSyntaxCharactersAreAliased#6" {
    try aliased(enum { @"a&b", B }, "ab", "a#amp;b");
}
test "MermaidGraphFixture.StateNamesProducingReservedAliasesAreRenamed#1" {
    try aliased(enum { @"sta#te", B }, "state_1", "sta#35;te");
}
test "MermaidGraphFixture.StateNamesProducingReservedAliasesAreRenamed#2" {
    try aliased(enum { class, B }, "class_1", "class");
}
fn guarded(
    comptime S: type,
    comptime T: type,
    desc: []const u8,
    comptime expected: []const u8,
) !void {
    const M = fsm.StateMachine(S, T, void, .{});
    var d = M.Definition.init(.A);
    const guards = [_]M.GuardClause{.{ .description = desc, .condition = .{ .sync = struct {
        fn run(_: *const void, _: *const T) bool {
            return true;
        }
    }.run } }};
    try d.permitAll(.A, std.enums.values(T)[0], std.enums.values(S)[1], &guards);
    try d.seal();
    try expect(&d, null, expected ++ "\n[*] --> A");
}
test "MermaidGraphFixture.MermaidGraph_EscapesLabelsAndGuardDescriptions" {
    const S = enum { A, @"B\n%% injected state" };
    const T = enum { @"X\n%% injected trigger" };
    const body = "\tBinjectedstate : B<br/>#37;#37; injected state\n" ++
        "\tA --> Binjectedstate : X<br/>#37;#37; injected trigger " ++
        "[guard<br/>#37;#37; injected guard]";
    try guarded(S, T, "guard\n%% injected guard", body);
}
test "MermaidGraphFixture.MermaidGraph_EscapesDynamicTransitionsAndClusters" {
    const S = enum { A, @"B\n%% injected state", @"Parent\n%% injected parent" };
    const T = enum { @"X\n%% injected trigger" };
    const M = fsm.StateMachine(S, T, void, .{});
    var d = M.Definition.init(.A);
    try d.permitDynamic(.A, .@"X\n%% injected trigger", struct {
        fn run(_: *const void, _: *const T) S {
            return .@"B\n%% injected state";
        }
    }.run);
    try d.describeRule(.{ .destinations = &.{.{
        .state = .@"B\n%% injected state",
        .criterion = "crit\n%% injected criterion",
    }} });
    try d.substateOf(.@"B\n%% injected state", .@"Parent\n%% injected parent");
    try d.seal();
    try expect(&d, null, "\tParentinjectedparent : Parent<br/>#37;#37; injected parent\n" ++
        "\tBinjectedstate : B<br/>#37;#37; injected state\n" ++
        "\tstate Parentinjectedparent {\n\t\tBinjectedstate\n\t}\n" ++
        "\tstate Decision1 <<choice>>\n\tA --> Decision1 : X<br/>#37;#37; injected trigger\n" ++
        "\tDecision1 --> Binjectedstate : X<br/>#37;#37; injected trigger " ++
        "[crit<br/>#37;#37; injected criterion]\n[*] --> A");
}
fn label(comptime T: type, desc: []const u8, comptime expected: []const u8) !void {
    try guarded(enum { A, B }, T, desc, "\tA --> B : " ++ expected);
}
test "MermaidGraphFixture.MermaidGraph_LineBreaksBecomeHtmlBreaks" {
    try label(enum { @"X\nY\r\nZ\rW" }, "g\nh", "X<br/>Y<br/>Z<br/>W [g<br/>h]");
}
test "MermaidGraphFixture.TransitionLabelsWithColonsAreEscaped" {
    try label(enum { @"Pay: now" }, "Limit: 100", "Pay#58; now [Limit#58; 100]");
}
test "MermaidGraphFixture.TransitionLabelsWithHtmlCharactersAreEscaped" {
    const escaped = "Add#lt;List#lt;int#gt;#gt; [x #lt; 5 #amp;#amp; y #gt; 2]";
    try label(enum { @"Add<List<int>>" }, "x < 5 && y > 2", escaped);
}
test "MermaidGraphFixture.LiteralEntityCodesInLabelsAreNotDecoded" {
    try label(enum { @"#58; #lt; #1" }, "##", "#35;58#59; #35;lt#59; #35;1 [#35;#35;]");
}
test "MermaidGraphFixture.HtmlCharactersAndLineBreaksInLabels_KeepBreakTokens" {
    try label(enum { @"a<b\nc>d" }, "<br/>", "a#lt;b<br/>c#gt;d [#lt;br/#gt;]");
}
