// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
// expect: expected at most 2 tuple fields; found 3
// case: TriggerWithParametersFixture.TooManyParametersDetected
const fsm = @import("zigui_stateless");
const Event = union(enum) { X: struct { []const u8, []const u8 } };
const M = fsm.StateMachine(enum { A, B }, Event, void, .{});

test {
    var d = M.Definition.init(.A);
    try d.permit(.A, .X, .B);
    try d.seal();
    var ctx: void = {};
    var machine = try M.init(&d, &ctx);
    _ = try machine.fire(.{ .X = .{ "a", "b", "c" } });
}
