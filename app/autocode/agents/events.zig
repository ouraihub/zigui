//! Provider-neutral events shared by the transport and UI-thread reducer.
pub const Backend = enum { pi, omp, dsh };
pub const install_state = @import("install_state.zig");
pub const Outcome = enum { completed, canceled, failed, timed_out };
pub const Decision = enum { allow_once, deny };
pub const Event = union(enum) {
    text_delta: []const u8,
    text_completed: []const u8,
    text_boundary,
    tool_started: struct { id: u64, label: []const u8 },
    tool_finished: struct { id: u64, failed: bool },
    permission_requested: struct { id: u64, summary: []const u8 },
    done: Outcome,
};
pub const Reply = struct { turn: u64, id: u64, decision: Decision };
