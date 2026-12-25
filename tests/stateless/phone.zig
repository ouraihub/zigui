// Business scenario: dotnet-state-machine/stateless, TelephoneCallExample/PhoneCall.cs.
const t = @import("std").testing;
const fsm = @import("zigui_stateless");
const State = enum { off_hook, ringing, connected, on_hold, destroyed };
const Event = union(enum) {
    dial: []const u8,
    connect,
    hold,
    resume_call,
    leave_message,
    destroy,
    mute,
    unmute,
    volume: u8,
    transfer: []const u8,
};
const Phone = struct {
    callee: []const u8 = "",
    starts: usize = 0,
    stops: usize = 0,
    muted: bool = false,
    volume: u8 = 0,
    transitions: usize = 0,
};
const M = fsm.StateMachine(State, Event, Phone, .{});

fn dial(p: *Phone, tr: *const M.Transition) void {
    p.callee = tr.event.dial;
}
fn start(p: *Phone, _: *const M.Transition) void {
    p.starts += 1;
}
fn stop(p: *Phone, _: *const M.Transition) void {
    p.stops += 1;
}
fn changed(p: *Phone, _: *const M.Transition) void {
    p.transitions += 1;
}
fn adjust(p: *Phone, tr: *const M.Transition) void {
    switch (tr.event.*) {
        .mute => p.muted = true,
        .unmute => p.muted = false,
        .volume => |value| p.volume = value,
        .transfer => |number| p.callee = number,
        else => unreachable,
    }
}
fn configure(d: *M.Definition) M.ConfigError!void {
    try d.permit(.off_hook, .dial, .ringing);
    try d.onEnter(.ringing, dial);
    try d.permit(.ringing, .connect, .connected);
    try d.onEnter(.connected, start);
    try d.onExit(.connected, stop);
    try d.permit(.connected, .hold, .on_hold);
    try d.permit(.connected, .leave_message, .off_hook);
    try d.substateOf(.on_hold, .connected);
    try d.permit(.on_hold, .resume_call, .connected);
    try d.permit(.on_hold, .destroy, .destroyed);
    try d.internal(.connected, .mute, adjust);
    try d.internal(.connected, .unmute, adjust);
    try d.internal(.connected, .volume, adjust);
    try d.internal(.connected, .transfer, adjust);
    try d.onTransitioned(changed);
}
const rules = M.define(.off_hook, configure);

test "telephone: held calls inherit controls and resume without restarting timer" {
    var phone: Phone = .{};
    var m = try M.init(&rules, &phone);
    _ = try m.fire(.{ .dial = "1001" });
    try t.expectEqualStrings("1001", phone.callee);
    try t.expectEqual(.ringing, m.state());
    _ = try m.fire(.connect);
    _ = try m.fire(.hold);
    try t.expect(m.isInState(.connected));
    _ = try m.fire(.mute);
    try t.expect(phone.muted);
    _ = try m.fire(.{ .volume = 70 });
    _ = try m.fire(.unmute);
    try t.expect(!phone.muted);
    try t.expectEqual(70, phone.volume);
    try t.expectEqual(.on_hold, m.state());
    try t.expectEqual(3, phone.transitions);
    _ = try m.fire(.resume_call);
    try t.expectEqual(.connected, m.state());
    _ = try m.fire(.{ .transfer = "1002" });
    try t.expectEqualStrings("1002", phone.callee);
    try t.expectEqual(1, phone.starts);
    try t.expectEqual(0, phone.stops);
    _ = try m.fire(.leave_message);
    try t.expectEqual(.off_hook, m.state());
    try t.expectEqual(1, phone.stops);
    try t.expectEqual(5, phone.transitions);
}

test "telephone: destroying a held phone exits connected exactly once" {
    var phone: Phone = .{};
    var m = try M.init(&rules, &phone);
    _ = try m.fire(.{ .dial = "1001" });
    _ = try m.fire(.connect);
    _ = try m.fire(.hold);
    _ = try m.fire(.destroy);
    try t.expectEqual(.destroyed, m.state());
    try t.expectEqual(1, phone.stops);
    try t.expect(!try m.canFire(.resume_call));
}
