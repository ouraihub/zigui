//! zigui base: what every package shares. Structured logging, stable failure codes, and the
//! pool and reporting primitives for background work (cancel, mailbox, generation, waker).
const failure = @import("errors/failure.zig");
const sinks = @import("logging/log_sinks.zig");

pub const log = @import("logging/log.zig");
pub const log_text = @import("logging/log_text.zig");
pub const Logger = log.Logger;
pub const Span = log.Span;
pub const SpanId = log.SpanId;
pub const SpanContext = log.SpanContext;
pub const MemorySink = sinks.MemorySink;
pub const FileSink = sinks.FileSink;
pub const DatedFileSink = sinks.DatedFileSink;

pub const Code = failure.Code;
pub const TraceId = failure.TraceId;
pub const Failure = failure.Failure;

pub const file_lock = @import("file_lock.zig");
pub const task = @import("tasks/task.zig");
pub const Waker = task.Waker;
pub const CancelToken = task.CancelToken;
pub const Generation = task.Generation;
pub const Mailbox = task.Mailbox;

/// A fixed-size worker pool for background jobs.
pub const TaskPool = @import("tasks/task_pool.zig").TaskPool;
/// Typed task submission with bounded delivery on the host thread.
pub const HostTasks = @import("tasks/host_tasks.zig").HostTasks;

test {
    _ = failure;
    _ = file_lock;
    _ = log;
    _ = sinks;
    _ = task;
    _ = TaskPool;
    _ = @import("tasks/host_tasks_test.zig");
}
