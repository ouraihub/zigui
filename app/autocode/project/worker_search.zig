//! Coalesced search work; the worker mutex protects all state except atomic cancellation checks.
const std = @import("std");
const project = @import("root.zig");
const text_search = @import("search.zig");
const Update = @import("worker_update.zig").Update;

pub const SearchState = struct {
    canceled: std.atomic.Value(bool) = .init(false),
    latest: ?Request = null,
    queued: bool = false,

    const Request = struct {
        query: [project.max_search_query]u8 = undefined,
        len: usize,
        generation: u64,
        options: text_search.SearchOptions,
    };

    /// The caller has already validated the query, including its length.
    pub fn queue(self: *SearchState, pending: *Update, query: []const u8, generation: u64, options: text_search.SearchOptions) void {
        self.canceled.store(true, .release);
        pending.clearSearch();
        self.latest = .{ .len = query.len, .generation = generation, .options = options };
        @memcpy(self.latest.?.query[0..query.len], query);
        self.queued = true;
    }

    pub fn refresh(self: *SearchState, pending: *Update) void {
        self.canceled.store(true, .release);
        pending.clearSearch();
        self.queued = self.latest != null;
    }

    pub fn cancel(self: *SearchState, pending: *Update) void {
        self.canceled.store(true, .release);
        self.queued = false;
        self.latest = null;
        pending.clearSearch();
    }

    pub fn take(self: *SearchState) ?Request {
        if (!self.queued) return null;
        self.queued = false;
        // Only the worker thread takes requests, after finishing the previous one.
        self.canceled.store(false, .release);
        return self.latest.?;
    }

    pub fn publish(self: *SearchState, pending: *Update, result: project.Error!project.SearchResult, generation: u64, stopped: bool) bool {
        if (stopped or self.canceled.load(.acquire)) {
            var stale: Update = .{ .search = result };
            stale.clearSearch();
            return false;
        }
        pending.search = result;
        pending.search_generation = generation;
        return true;
    }

    pub fn failQueued(self: *SearchState, pending: *Update, err: project.Error) void {
        if (!self.queued) return;
        pending.search = err;
        pending.search_generation = self.latest.?.generation;
        self.queued = false;
    }
};

test "workspace search supersedes or cancels without changing the preview generation" {
    const t = std.testing;
    var state: SearchState = .{};
    var pending: Update = .{};
    defer pending.deinit(t.allocator);
    state.queue(&pending, "first", 1, .{});
    const first = state.take().?;
    try t.expectEqualStrings("first", first.query[0..first.len]);
    var query = "second".*;
    state.queue(&pending, &query, 2, .{ .context_lines = 4 });
    @memset(&query, 'x');
    try t.expect(state.canceled.load(.acquire));
    var stale: project.SearchResult = .{ .arena = .init(t.allocator) };
    _ = try stale.arena.allocator().dupe(u8, "old result");
    try t.expect(!state.publish(&pending, stale, first.generation, false));
    try t.expect(pending.search == null);

    const newest = state.take().?;
    try t.expectEqualStrings("second", newest.query[0..newest.len]);
    try t.expectEqual(@as(usize, 4), newest.options.context_lines);
    try t.expect(!state.canceled.load(.acquire));
    pending.preview = .{ .bytes = try t.allocator.dupe(u8, "preview") };
    pending.generation = 7;
    var result: project.SearchResult = .{ .arena = .init(t.allocator) };
    _ = try result.arena.allocator().dupe(u8, "pending result");
    try t.expect(state.publish(&pending, result, newest.generation, false));
    try t.expectEqual(@as(u64, 2), pending.search_generation);
    state.cancel(&pending);
    try t.expect(pending.search == null);
    try t.expectEqual(@as(u64, 0), pending.search_generation);
    try t.expectEqual(@as(u64, 7), pending.generation);
    try t.expectEqualStrings("preview", pending.preview.?.bytes);

    state.queue(&pending, "third", 3, .{});
    state.cancel(&pending);
    try t.expect(state.take() == null);
}

test "workspace search refreshes the latest query and reports terminal failures" {
    const t = std.testing;
    var state: SearchState = .{};
    var pending: Update = .{};
    defer pending.deinit(t.allocator);
    state.queue(&pending, "query", 4, .{});
    const first = state.take().?;
    state.refresh(&pending);
    try t.expect(!state.publish(&pending, error.Canceled, first.generation, false));
    try t.expect(pending.search == null);

    const replay = state.take().?;
    try t.expectEqualStrings("query", replay.query[0..replay.len]);
    try t.expectEqual(first.generation, replay.generation);
    try t.expect(!state.publish(&pending, error.Canceled, replay.generation, true));
    try t.expect(pending.search == null);
    state.refresh(&pending);
    state.failQueued(&pending, error.ReadFailed);
    try t.expectError(error.ReadFailed, pending.search.?);
    try t.expectEqual(replay.generation, pending.search_generation);
    try t.expect(state.take() == null);

    state.cancel(&pending);
    state.refresh(&pending);
    try t.expect(state.take() == null);
}
