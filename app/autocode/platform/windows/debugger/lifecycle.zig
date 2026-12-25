const fsm = @import("zigui_stateless");

pub const State = enum { starting, running, paused, stopping, stopped };
pub const Event = enum { started, paused, resumed, disconnect, canceled, ended, failed };
const Context = struct {};
pub const Machine = fsm.StateMachine(State, Event, Context, .{ .firing_mode = .immediate });

fn configure(d: *Machine.Definition) Machine.ConfigError!void {
    try d.permit(.starting, .started, .running);
    // A stopped event can arrive before configurationDone's response.
    try d.permit(.starting, .paused, .paused);
    try d.permit(.starting, .disconnect, .stopping);
    try d.permit(.starting, .canceled, .stopped);
    try d.permit(.starting, .ended, .stopped);
    try d.permit(.starting, .failed, .stopped);
    try d.permit(.running, .paused, .paused);
    try d.permit(.running, .disconnect, .stopping);
    try d.permit(.running, .canceled, .stopped);
    try d.permit(.running, .ended, .stopped);
    try d.permit(.running, .failed, .stopped);
    try d.permit(.paused, .resumed, .running);
    try d.permit(.paused, .disconnect, .stopping);
    try d.permit(.paused, .canceled, .stopped);
    try d.permit(.paused, .ended, .stopped);
    try d.permit(.paused, .failed, .stopped);
    try d.permit(.stopping, .canceled, .stopped);
    try d.permit(.stopping, .ended, .stopped);
    try d.permit(.stopping, .failed, .stopped);
}

pub const definition = Machine.define(.starting, configure);

pub const Controller = struct {
    current: State = .starting,

    pub fn state(self: *const Controller) State {
        return self.current;
    }

    pub fn transition(self: *Controller, event: Event) bool {
        var ctx: Context = .{};
        var machine = Machine.initExternal(&definition, &ctx, &self.current) catch unreachable;
        return (machine.tryFire(event) catch unreachable) == .ok;
    }
};

test "debugger lifecycle: an early breakpoint is resumable, stopping never is" {
    const t = @import("std").testing;
    var controller: Controller = .{};
    try t.expect(controller.transition(.paused));
    try t.expect(controller.transition(.resumed));
    try t.expect(controller.transition(.disconnect));
    try t.expect(!controller.transition(.paused));
    try t.expect(!controller.transition(.resumed));
}

test "debugger lifecycle: rejects late events and resumes only from paused" {
    const t = @import("std").testing;
    var controller: Controller = .{};
    try t.expect(!controller.transition(.resumed));
    try t.expect(controller.transition(.started));
    try t.expect(controller.transition(.paused));
    try t.expect(controller.transition(.resumed));
    try t.expect(!controller.transition(.resumed));
    try t.expect(controller.transition(.disconnect));
    try t.expect(!controller.transition(.started));
    try t.expect(controller.transition(.ended));
    try t.expect(!controller.transition(.canceled));
    try t.expectEqual(.stopped, controller.state());
}
