//! DAP session values and trace metadata. The trace never retains adapter-supplied payloads.
pub const session = @import("debugger_session.zig");
pub const capacity = 128;
pub const inspection = @import("debugger_inspection.zig");

pub const Entry = struct {
    direction: enum { sent, received },
    kind: enum { request, response, event, unknown },
    name: Name,
    seq: ?u31,
    bytes: usize,
    success: ?bool = null,
};

pub const Name = enum {
    initialize,
    launch,
    setBreakpoints,
    configurationDone,
    @"continue",
    next,
    stepIn,
    stepOut,
    pause,
    threads,
    disconnect,
    initialized,
    stopped,
    terminated,
    exited,
    continued,
    thread,
    process,
    output,
    breakpoint,
    other,
    stackTrace,
    scopes,
    variables,
};
