// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
// expect: expected at most 2 tuple fields; found 3
// case: ParameterConversionTests.Validate_ShouldThrowArgumentException_WhenArgsGreaterThanExpected
const fsm = @import("zigui_stateless");
const Event = union(enum) { X: struct { i32, i32 } };
const M = fsm.StateMachine(enum { A, B }, Event, void, .{});

test {
    var d = M.Definition.init(.A);
    try d.permit(.A, .X, .B);
    try d.seal();
    var ctx: void = {};
    var machine = try M.init(&d, &ctx);
    _ = try machine.fire(.{ .X = .{ 5, 10, 15 } });
}
