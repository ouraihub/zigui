//! Value contracts shared by all dataflow blocks.
const std = @import("std");

pub const Status = enum(u8) { active, completing, completed, faulted, canceled };
pub const Offer = enum { accepted, declined, postponed, permanently_declined, not_available };
pub const PostError = error{ Closed, Full };
pub const SendError = error{ Closed, Canceled };
pub const LinkError = error{ DifferentGraph, InvalidOptions, OutOfMemory, Cycle };
pub const InitError = std.mem.Allocator.Error || std.Thread.SpawnError ||
    error{ InvalidOptions, Closed, ConcurrencyUnavailable };

/// An execution backend must start work concurrently, returning an owned join handle.
pub const Scheduler = struct {
    context: *anyopaque,
    spawn: *const fn (*anyopaque, *const fn (*anyopaque) void, *anyopaque) InitError!std.Thread,
};

pub const Options = struct {
    name_format: []const u8 = "{0} Id={1}",
    initially_canceled: bool = false,
    capacity: usize = 16,
    max_concurrency: usize = 1,
    /// Yield the worker after this many input callbacks. Null keeps draining.
    max_messages_per_task: ?usize = null,
    ensure_ordered: bool = true,
    greedy: bool = true,
    max_groups: ?usize = null,
    partial: enum { emit, discard } = .emit,
    scheduler: ?Scheduler = null,
};

pub const Metrics = struct {
    accepted: u64 = 0,
    delivered: u64 = 0,
    queued: usize = 0,
    peak_queued: usize = 0,
    running: usize = 0,
    peak_running: usize = 0,
    worker_yields: u64 = 0,
    processing_ns: i128 = 0,
    errors: usize = 0,
    postponed: u64 = 0,
    dropped: u64 = 0,
};

pub const Trace = struct {
    context: *anyopaque,
    /// Under graph lock: copy the event only, do not re-enter the graph.
    record: *const fn (*anyopaque, usize, Event) void,
    pub const Event = enum { accepted, started, returned, delivered, completed, faulted, canceled, created, linked, unlinked };
};

/// The callback borrows this token until it returns. Cancellation is cooperative.
pub const Token = struct {
    graph: ?*const @import("../runtime/graph.zig").Graph = null,
    requested: std.atomic.Value(bool) = .init(false),
    pub fn check(self: *const Token) error{Canceled}!void {
        if (self.requested.load(.acquire)) return error.Canceled;
    }
};
