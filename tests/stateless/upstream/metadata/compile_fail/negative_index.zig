// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
// expect: type 'usize' cannot represent integer value '-1'
// case: ParameterConversionTests.Unpack_ShouldThrowArgumentException_WhenIndexLessThanZero
const fsm = @import("zigui_stateless");
const Event = union(enum) { X: [3]i32 };
const M = fsm.StateMachine(enum { A, B }, Event, void, .{});

test {
    var d = M.Definition.init(.A);
    try d.permit(.A, .X, .B);
    try d.seal();
    var ctx: void = {};
    var machine = try M.init(&d, &ctx);
    const event: M.Input = .{ .X = .{ 5, 10, 15 } };
    _ = try machine.fire(event);
    _ = event.X[-1];
}
