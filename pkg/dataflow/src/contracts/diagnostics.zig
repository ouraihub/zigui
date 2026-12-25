//! Snapshot and lifecycle contracts for graph diagnostics.
const c = @import("types.zig");

pub const Snapshot = struct {
    id: usize,
    status: c.Status,
    goal: c.Status,
    metrics: c.Metrics,
};

pub const Event = enum { created, linked, unlinked, snapshot };

/// A diagnostic sink receives immutable state copied while the graph is locked.
pub const Sink = struct {
    context: *anyopaque,
    record: *const fn (*anyopaque, Event, Snapshot) void,
};
