// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
// expect: missing tuple field with index 1
// case: TriggerWithParametersFixture.IncompatibleParameterListIsNotValid
const fsm = @import("zigui_stateless");
const Event = union(enum) { X: struct { i32, []const u8 } };
const M = fsm.StateMachine(enum { A, B }, Event, void, .{});

test {
    var d = M.Definition.init(.A);
    try d.permit(.A, .X, .B);
    try d.seal();
    var ctx: void = {};
    var machine = try M.init(&d, &ctx);
    _ = try machine.fire(.{ .X = .{123} });
}
