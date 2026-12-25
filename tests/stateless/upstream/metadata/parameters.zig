// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const fsm = @import("zigui_stateless");
const t = std.testing;
const State = enum { A, B };
const String = []const u8;
const Pair = struct { String, String };
const Mixed = struct { i32, String };
const Triple = struct { i32, String, []const bool };

fn Binding(comptime Payload: type) type {
    return struct {
        const Event = union(enum) { X: Payload, Y };
        const M = fsm.StateMachine(State, Event, @This(), .{});
        received: ?M.Input = null,

        fn accept(ctx: *@This(), change: *const M.Transition) void {
            ctx.received = change.event.*;
        }

        fn deliver(value: Payload) !M.Input {
            var d = M.Definition.init(.A);
            try d.permit(.A, .X, .B);
            try d.onEnterFrom(.B, .X, accept);
            try d.seal();
            var ctx: @This() = .{};
            var machine = try M.init(&d, &ctx);
            try t.expectEqual(.ok, try machine.fire(.{ .X = value }));
            return ctx.received orelse error.MissingEvent;
        }
    };
}

fn unpack() ![3]i32 {
    return (try Binding([3]i32).deliver(.{ 5, 10, 15 })).X;
}

// CLR: Payload fields replace object[] unpacking, including nullable elements.
test "ParameterConversionTests.Unpack_ShouldReturnArg_WhenValidationSucceeds" {
    try t.expectEqual([3]i32{ 5, 10, 15 }, try unpack());
    const names = try Binding([3]?String).deliver(.{ "John", null, "Doe" });
    try t.expectEqual(null, names.X[1]);
}

// CLR: Null arrays fail compilation (null_args.zig); a present array reaches the action.
test "ParameterConversionTests.Unpack_ShouldThrowArgumentNullException_WhenArgsIsNull" {
    try t.expectEqual(5, (try unpack())[0]);
}

// DIFF: No implicit null unpack; an absent argument must be modeled explicitly.
test "ParameterConversionTests.Unpack_ShouldReturnNull_WhenArgsLengthIsZero" {
    const event = try Binding(?i32).deliver(null);
    try t.expectEqual(null, event.X);
}

// CLR: Constant invalid indices fail compilation (past_end.zig); check the last valid index.
test "ParameterConversionTests.Unpack_ShouldThrowArgumentException_WhenArgsLengthLessThanIndex" {
    try t.expectEqual(15, (try unpack())[2]);
}

// CLR: Negative indices fail compilation (negative_index.zig); check the lower bound.
test "ParameterConversionTests.Unpack_ShouldThrowArgumentException_WhenIndexLessThanZero" {
    try t.expectEqual(5, (try unpack())[0]);
}

// CLR: Incompatible unpack fails compilation (wrong_type.zig); no boxed conversion.
test "ParameterConversionTests.Unpack_ShouldThrowArgumentException_WhenTypeIsNotAssignable" {
    const received = try unpack();
    try t.expectEqual(@as(i32, 5), received[0]);
}

// DIFF: Empty payload defaults belong to the event type, not an Unpack overload.
test "ParameterConversionTests.Unpack_ShouldReturnDefault_When2ParameterMethodCalled" {
    const Payload = struct { number: i32 = 0, char: u16 = 0, flag: bool = false };
    const event = try Binding(Payload).deliver(.{});
    try t.expectEqual(0, event.X.number);
    try t.expectEqual(0, event.X.char);
    try t.expect(!event.X.flag);
}

// CLR: A third field fails compilation (extra_int.zig); dispatch the accepted pair.
test "ParameterConversionTests.Validate_ShouldThrowArgumentException_WhenArgsGreaterThanExpected" {
    const event = try Binding(struct { i32, i32 }).deliver(.{ 5, 10 });
    try t.expectEqual(5, event.X[0]);
    try t.expectEqual(10, event.X[1]);
}

// CLR: Typed dispatch replaces runtime validation against Type[].
test "ParameterConversionTests.Validate_ShouldWorkWithoutException_WhenEverythingExpectedIsProvided" {
    try t.expectEqual([3]i32{ 5, 10, 15 }, try unpack());
}

test "TriggerWithParametersFixture.DescribesUnderlyingTrigger" {
    const event = try Binding(String).deliver("arg");
    try t.expectEqual(.X, Binding(String).M.tag(&event));
}

// CLR: The compiler validates the payload type before dispatch.
test "TriggerWithParametersFixture.ParametersOfCorrectTypeAreAccepted" {
    try t.expectEqualStrings("arg", (try Binding(String).deliver("arg")).X);
}

// CLR: Explicit pointer erasure replaces implicit reference-type polymorphism.
test "TriggerWithParametersFixture.ParametersArePolymorphic" {
    const value: String = "arg";
    const event = try Binding(*const anyopaque).deliver(@ptrCast(&value));
    const received: *const String = @ptrCast(@alignCast(event.X));
    try t.expectEqualStrings("arg", received.*);
}

// CLR: Passing 123 fails compilation (wrong_string.zig); only an explicit string is valid.
test "TriggerWithParametersFixture.IncompatibleParametersAreNotValid" {
    try t.expectEqualStrings("123", (try Binding(String).deliver("123")).X);
}

fn deliverPair() !void {
    const event = try Binding(Pair).deliver(.{ "a", "b" });
    try t.expectEqualStrings("a", event.X[0]);
    try t.expectEqualStrings("b", event.X[1]);
}

// CLR: Missing tuple fields fail compilation (missing_string.zig).
test "TriggerWithParametersFixture.TooFewParametersDetected" {
    try deliverPair();
}

// CLR: Extra tuple fields fail compilation (extra_string.zig).
test "TriggerWithParametersFixture.TooManyParametersDetected" {
    try deliverPair();
}

const Press = Binding(State).M;
fn select(_: *const Binding(State), event: *const Press.Input) State {
    return event.X;
}
fn selectAsync(_: *const Binding(State), event: *const Press.Input, io: std.Io) Press.SelectorTask {
    return io.async(struct {
        fn run(state: State) fsm.CallbackError!State {
            return state;
        }
    }.run, .{event.X});
}

test "TriggerWithParametersFixture.StateParameterIsNotAmbiguous" {
    var d = Press.Definition.init(.A);
    try d.permitDynamicIf(.A, .X, select, null);
    try d.seal();
    var ctx: Binding(State) = .{};
    var machine = try Press.init(&d, &ctx);
    _ = try machine.fire(.{ .X = .B });
    try t.expectEqual(.B, machine.state());
}

test "TriggerWithParametersFixture.StateParameterIsNotAmbiguousAsync" {
    var d = Press.Definition.init(.A);
    try d.permitDynamicAsync(.A, .X, selectAsync);
    try d.seal();
    var ctx: Binding(State) = .{};
    var machine = try Press.init(&d, &ctx);
    var result = machine.fireAsync(t.io, .{ .X = .B });
    _ = try result.await(t.io);
    try t.expectEqual(.B, machine.state());
}

fn deliverMixed() !void {
    const event = try Binding(Mixed).deliver(.{ 123, "arg" });
    try t.expectEqual(123, event.X[0]);
    try t.expectEqualStrings("arg", event.X[1]);
}

// CLR: Omitting the string fails compilation (missing_mixed.zig).
test "TriggerWithParametersFixture.IncompatibleParameterListIsNotValid" {
    try deliverMixed();
}

// CLR: A typed tuple replaces a runtime Type[] signature.
test "TriggerWithParametersFixture.ParameterListOfCorrectTypeAreAccepted" {
    try deliverMixed();
}

// CLR: Inspect the dispatched union payload type instead of ArgumentTypes.
test "TriggerWithParametersFixture.Arguments_Returs_Single_Argument" {
    const event = try Binding(i32).deliver(123);
    try t.expect(@FieldType(@TypeOf(event), "X") == i32);
    try t.expectEqual(123, event.X);
}

// CLR: Tuple fields expose ordered argument types instead of ArgumentTypes.
test "TriggerWithParametersFixture.Arguments_Returs_Two_Arguments" {
    try deliverMixed();
    const P = @FieldType(Binding(Mixed).M.Input, "X");
    try t.expectEqual(2, @typeInfo(P).@"struct".field_names.len);
    try t.expect(@FieldType(P, "0") == i32 and @FieldType(P, "1") == String);
}

// CLR: The third tuple field is a bool slice, not a List<bool>.
test "TriggerWithParametersFixture.Arguments_Returs_Three_Arguments" {
    const event = try Binding(Triple).deliver(.{ 123, "arg", &.{ true, false } });
    const P = @FieldType(@TypeOf(event), "X");
    try t.expectEqual(3, @typeInfo(P).@"struct".field_names.len);
    try t.expect(@FieldType(P, "0") == i32 and @FieldType(P, "1") == String);
    try t.expect(@FieldType(P, "2") == []const bool);
    try t.expectEqualSlices(bool, &.{ true, false }, event.X[2]);
}
