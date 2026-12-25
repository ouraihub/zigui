const fsm = @import("zigui_stateless");
const M = fsm.StateMachine(enum { a, b, c }, enum { go }, void, .{});
fn configure(d: *M.Definition) M.ConfigError!void {
    try d.permit(.a, .go, .b);
    try d.permit(.c, .go, .a);
}
test {
    _ = M.define(.a, configure);
}
