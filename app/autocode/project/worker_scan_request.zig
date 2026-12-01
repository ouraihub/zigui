//! Owned tree configuration and expansion requests for the project worker.
const std = @import("std");
const project = @import("root.zig");
const Allocator = std.mem.Allocator;

pub const ScanRequest = struct {
    policy: ?project.ScanPolicy.Owned = null,
    paths: std.StringHashMapUnmanaged(void) = .empty,
    finder: ?u64 = null,

    pub fn deinit(self: *ScanRequest, allocator: Allocator) void {
        if (self.policy) |*policy| policy.deinit();
        var keys = self.paths.keyIterator();
        while (keys.next()) |key| allocator.free(key.*);
        self.paths.deinit(allocator);
    }

    pub fn apply(self: *ScanRequest, model: *project.Model) Allocator.Error!bool {
        const changed = self.policy != null or self.paths.count() != 0;
        if (self.policy) |policy| model.adoptPolicy(policy);
        self.policy = null;
        try model.adoptExpansions(&self.paths);
        return changed;
    }
};
