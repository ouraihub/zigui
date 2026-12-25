//! Provider-neutral events shared by the transport and UI-thread reducer.
pub const Backend = enum { pi, omp, dsh };

/// Ordered runtime values shared by model catalogs, the picker, and engine adapters.
pub const Effort = enum(u3) { off, minimal, low, medium, high, xhigh, max };

/// An exact model identity. `provider` is required for native selections and absent
/// for managed selections, whose source is independently bound to the conversation.
pub const ModelChoice = struct {
    id: []const u8,
    provider: ?[]const u8 = null,
};

/// Read-only native catalog row. The catalog owner keeps the strings alive.
pub const Model = struct {
    id: []const u8,
    provider: []const u8,
    label: []const u8,
    efforts: u8 = 0,
};

pub const Catalog = union(enum) { idle, loading, failed, ready: []const Model };
pub const install_state = @import("engines/install_state.zig");
pub const Outcome = enum { completed, canceled, failed, timed_out };
pub const Decision = enum { allow_once, deny };
pub const Event = union(enum) {
    text_delta: []const u8,
    thought_delta: []const u8,
    text_completed: []const u8,
    text_boundary,
    native_id: []const u8,
    tool_started: struct { id: u64, label: []const u8 },
    tool_finished: struct { id: u64, failed: bool },
    permission_requested: struct { id: u64, summary: []const u8 },
    done: Outcome,
};
pub const Reply = struct { turn: u64, id: u64, decision: Decision };
