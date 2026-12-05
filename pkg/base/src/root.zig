//! zigui base: what every package shares. Structured logging, stable failure codes, and the
//! pool and reporting primitives for background work (cancel, mailbox, generation, waker).
const failure = @import("failure.zig");
const sinks = @import("log_sinks.zig");

pub const log = @import("log.zig");
pub const log_text = @import("log_text.zig");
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

pub const task = @import("task.zig");
pub const Waker = task.Waker;
pub const CancelToken = task.CancelToken;
pub const Generation = task.Generation;
pub const Mailbox = task.Mailbox;

/// A fixed-size worker pool for background jobs.
pub const TaskPool = @import("task_pool.zig").TaskPool;

test {
    _ = failure;
    _ = log;
    _ = sinks;
    _ = task;
    _ = TaskPool;
}
