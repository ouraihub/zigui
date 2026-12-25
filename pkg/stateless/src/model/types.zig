pub const MermaidDirection = enum {
    LR,
    RL,
    TB,
    BT,

    pub fn fromInt(value: i32) error{InvalidDirection}!MermaidDirection {
        return @import("std").enums.fromInt(MermaidDirection, value) orelse error.InvalidDirection;
    }
};

pub const Options = struct {
    mode: enum { static, dynamic } = .static,
    max_transitions: usize = 32,
    max_hooks: usize = 32,
    max_callbacks: usize = 8,
    max_guard_failures: usize = 16,
    firing_mode: enum { queued, immediate } = .queued,
    strict: bool = true,
    check_reachability: bool = true,
    /// Zero rejects recursive fire; otherwise defer nested events in FIFO order.
    queue_capacity: usize = 8,
    snapshot_version: u32 = 1,
};

pub const FireResult = enum { ok, internal, ignored, not_permitted, guard_rejected, queued };
pub const CallbackError = error{ CallbackFailed, Canceled };
pub const QueryError = CallbackError || error{ AsyncRequired, AmbiguousTransition };
pub const FireError = QueryError || error{
    Reentrant,
    UnhandledTrigger,
    GuardRejected,
    QueueFull,
    NoPendingCall,
};
pub const ConfigError = error{
    Frozen,
    TableFull,
    OutOfMemory,
    DuplicateRule,
    SelfTransition,
    DuplicateParent,
    HierarchyCycle,
    InvalidInitialTransition,
    DuplicateInitialTransition,
    UnreachableState,
    InvalidRule,
    MissingHook,
    MissingRule,
};
