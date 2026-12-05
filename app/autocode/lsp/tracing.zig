//! Local operations use the host logger and carry their trace explicitly across workers.
const std = @import("std");
const base = @import("zigui_base");

pub const Config = struct {
    logger: base.Logger = .disabled,
    clock: ?base.log.MonotonicClock = null,

    pub fn start(self: Config, io: std.Io) ?base.log.Span {
        const clock = self.clock orelse return null;
        // Keep a trace for panic association even when ordinary logs are disabled.
        var seed: u64 = undefined;
        io.random(std.mem.asBytes(&seed));
        var random = std.Random.DefaultPrng.init(seed);
        return .start(self.logger, clock, base.TraceId.generate(random.random()));
    }

    pub fn child(self: Config, parent: base.log.SpanContext) ?base.log.Span {
        return .child(self.logger, self.clock orelse return null, parent);
    }
};

pub fn trace(span: ?base.log.Span) base.TraceId {
    return if (span) |value| value.trace else .none;
}

pub fn failure(err: anyerror, fallback: base.Code) base.log.Outcome {
    return .{ .failure = switch (err) {
        error.Canceled, error.StaleDocument, error.SessionStopped => .canceled,
        error.Timeout, error.TimedOut, error.InitializeTimeout => .timeout,
        error.OutOfMemory => .out_of_memory,
        error.FileNotFound, error.ExecutableNotFound => .not_found,
        error.AccessDenied, error.PermissionDenied => .unauthorized,
        error.ExecutableChanged => .conflict,
        error.InvalidRoot, error.InvalidRootUri, error.InvalidPosition => .invalid_input,
        else => fallback,
    } };
}

pub const StartupPhase = enum { prepare, approval, launch, initialize };

pub fn startupEvent(span: ?base.log.Span, phase: StartupPhase) void {
    if (span) |value| value.event(.debug, "app.lsp.startup.phase", .{ .phase = phase });
}

pub fn finishStartup(span: *?base.log.Span, phase: StartupPhase, outcome: base.log.Outcome) void {
    if (span.*) |*value| value.finish("app.lsp.startup.finished", outcome, .{ .phase = phase });
    span.* = null;
}

pub fn responseOutcome(rpc_error: ?@import("protocol.zig").Value, has_result: bool) base.log.Outcome {
    const rpc = @import("protocol.zig");
    if (rpc_error) |value| {
        // RequestCancelled, ContentModified, and ServerCancelled are standard LSP codes.
        // Neither the raw server code nor its message/data are logged.
        const code = rpc.integer(rpc.get(value, "code"));
        return .{ .failure = if (code == -32800 or code == -32801 or code == -32802) .canceled else .unavailable };
    }
    return if (has_result) .success else .{ .failure = .invalid_input };
}
