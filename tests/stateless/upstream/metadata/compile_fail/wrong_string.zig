// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
// expect: expected type '[]const u8', found 'comptime_int'
// case: TriggerWithParametersFixture.IncompatibleParametersAreNotValid
const fsm = @import("zigui_stateless");
const Event = union(enum) { X: []const u8 };
const M = fsm.StateMachine(enum { A, B }, Event, void, .{});

test {
    var d = M.Definition.init(.A);
    try d.permit(.A, .X, .B);
    try d.seal();
    var ctx: void = {};
    var machine = try M.init(&d, &ctx);
    _ = try machine.fire(.{ .X = 123 });
}
