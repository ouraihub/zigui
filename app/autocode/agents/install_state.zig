//! Desktop-safe engine inventory and operation results. No package manager implementation.
pub const Inventory = struct {
    path: ?[]const u8 = null,
    managed: bool = false,
};

pub const Operation = enum { install, prepare, remove };
pub const Notice = enum {
    installed,
    removed,
    runtime_missing,
    ownership_unknown,
    changed,
    agent_running,
    timed_out,
    failed,
};
pub const Confirmation = struct {
    /// Borrowed until dismissed or committed. No shell evaluation.
    details: []const u8,
    system: bool,
};
