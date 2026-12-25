//! Owned tree configuration and expansion requests for the project worker.
const std = @import("std");
const project = @import("../root.zig");
const Allocator = std.mem.Allocator;

pub const Job = struct {
    operation: project.ScanOperation,
    generation: u64,

    pub fn take(slot: *?Job) ?Job {
        const job = slot.*;
        slot.* = null;
        return job;
    }

    pub fn result(job: Job, value: project.Error!project.Snapshot, phase: project.ScanOperation.Phase) project.ScanResult {
        return .init(job.operation, job.generation, value, phase);
    }
};

pub const ScanRequest = struct {
    policy: ?project.ScanPolicy.Owned = null,
    paths: std.StringHashMapUnmanaged(void) = .empty,
    tree_generation: u64 = 0,
    tree: ?Job = null,
    finder: ?Job = null,

    pub fn deinit(self: *ScanRequest, allocator: Allocator) void {
        if (self.tree) |*job| job.operation.discard(.canceled);
        if (self.finder) |*job| job.operation.discard(.canceled);
        if (self.policy) |*policy| policy.deinit();
        var keys = self.paths.keyIterator();
        while (keys.next()) |key| allocator.free(key.*);
        self.paths.deinit(allocator);
    }

    pub fn apply(self: *ScanRequest, model: *project.Model) Allocator.Error!void {
        if (self.policy) |policy| model.adoptPolicy(policy);
        self.policy = null;
        try model.adoptExpansions(&self.paths);
    }
};
