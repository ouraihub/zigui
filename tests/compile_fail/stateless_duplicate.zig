const fsm = @import("zigui_stateless");
const M = fsm.StateMachine(enum { a, b }, enum { go }, void, .{});
fn configure(d: *M.Definition) M.ConfigError!void {
    try d.permit(.a, .go, .b);
    try d.ignore(.a, .go);
}
test {
    _ = M.define(.a, configure);
}
