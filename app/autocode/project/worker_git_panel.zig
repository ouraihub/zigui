//! Git panel subscription and generation handling, guarded by the worker mutex.
const std = @import("std");
const Update = @import("worker_update.zig").Update;
const Result = @import("autocode_project_contract").GitPanelResult;

/// Only the cancellation flag is read outside the worker lock during a scan.
pub const State = struct {
    canceled: std.atomic.Value(bool) = .init(false),
    enabled: ?u64 = null,
    requested: bool = false,

    /// Supersede active work; a null generation unsubscribes from future refreshes.
    pub fn subscribe(self: *State, pending: *Update, generation: ?u64) void {
        self.canceled.store(true, .release);
        pending.clearGitPanel();
        self.enabled = generation;
        self.requested = generation != null;
    }

    /// Replay any active subscription when new scan settings are installed.
    pub fn reconfigure(self: *State, pending: *Update) void {
        self.subscribe(pending, self.enabled);
    }

    /// Consume a request, or refresh the subscribed generation on a watch wake.
    pub fn take(self: *State, watched: bool) ?u64 {
        const generation = self.enabled orelse return null;
        if (!watched and !self.requested) return null;
        self.requested = false;
        self.canceled.store(false, .release);
        return generation;
    }

    /// Consume a completed scan, releasing stale results without scheduling a wake.
    pub fn publish(
        self: *State,
        pending: *Update,
        result: Result,
        generation: u64,
        stopped: bool,
    ) bool {
        if (stopped or self.canceled.load(.acquire)) {
            var stale = result;
            stale.deinit();
            return false;
        }
        pending.clearGitPanel();
        pending.git_panel = result;
        pending.git_panel_generation = generation;
        return true;
    }

    /// A terminal request failure ends the subscription with an unavailable result.
    pub fn fail(self: *State, pending: *Update) void {
        const generation = self.enabled orelse return;
        self.subscribe(pending, null);
        pending.git_panel = .unavailable;
        pending.git_panel_generation = generation;
    }
};
