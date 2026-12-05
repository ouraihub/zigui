//! One owner for each project scan, from submission through result acceptance or discard.
const std = @import("std");
const base = @import("zigui_base");
const project = @import("root.zig");

pub const ScanOperation = struct {
    span: base.log.Span,
    kind: Kind,

    pub const Kind = enum { initial, configure, expand, finder, watch };
    pub const Phase = enum { submit, model, watch, apply, scan, wait };
    pub const Discard = enum { canceled, superseded };

    pub fn start(logger: base.Logger, io: *const std.Io, kind: Kind) ScanOperation {
        var seed: u64 = undefined;
        io.random(std.mem.asBytes(&seed));
        var random = std.Random.DefaultPrng.init(seed);
        const scan: ScanOperation = .{
            .span = .start(logger, base.log.ioMonotonicClock(io), base.TraceId.generate(random.random())),
            .kind = kind,
        };
        scan.span.event(.info, "app.workspace.scan_started", .{ .kind = kind });
        return scan;
    }

    pub fn warn(self: *const ScanOperation, phase: Phase, code: base.Code) void {
        self.span.event(.warn, "app.workspace.scan_failed", .{ .kind = self.kind, .phase = phase, .code = code });
    }

    pub fn fail(self: *ScanOperation, phase: Phase, err: anyerror) void {
        const code = failureCode(err);
        if (code != .canceled) self.warn(phase, code);
        self.span.finish("app.workspace.scan_finished", .{ .failure = code }, .{ .kind = self.kind });
    }

    pub fn discard(self: *ScanOperation, reason: Discard) void {
        self.span.finish("app.workspace.scan_finished", .{ .failure = .canceled }, .{ .kind = self.kind, .reason = reason });
    }
};

fn failureCode(err: anyerror) base.Code {
    return switch (err) {
        error.Canceled => .canceled,
        error.OutOfMemory => .out_of_memory,
        error.InvalidRelativePath, error.InvalidUtf8 => .invalid_input,
        error.InvalidRoot, error.WatchFailed, error.EntryLimitExceeded, error.SystemResources => .unavailable,
        error.FileNotFound => .not_found,
        else => .storage,
    };
}

pub const ScanResult = struct {
    operation: ScanOperation,
    generation: u64,
    value: project.Error!project.Snapshot,

    /// Report actual failure before any later invalidation can discard the result.
    pub fn init(operation: ScanOperation, generation: u64, value: project.Error!project.Snapshot, phase: ScanOperation.Phase) ScanResult {
        var result: ScanResult = .{ .operation = operation, .generation = generation, .value = value };
        if (value) |_| {} else |err| if (err != error.Canceled) result.operation.fail(phase, err);
        return result;
    }

    /// Accepting transfers the snapshot to the consumer and ends a successful scan.
    pub fn accept(self: *ScanResult) project.Error!project.Snapshot {
        const snapshot = self.value catch |err| {
            if (err == error.Canceled) self.operation.discard(.canceled);
            return err;
        };
        self.operation.span.finish("app.workspace.scan_finished", .success, .{ .kind = self.operation.kind });
        return snapshot;
    }

    pub fn discard(self: *ScanResult, reason: ScanOperation.Discard) void {
        self.operation.discard(reason);
        if (self.value) |snapshot| {
            var owned = snapshot;
            owned.deinit();
        } else |_| {}
    }
};
