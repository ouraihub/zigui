//! Values shared by the launcher, native workers and shell. No UI objects or host handles.
const Allocator = @import("std").mem.Allocator;
pub const Adapter = @import("debugger_adapter.zig").Adapter;
pub const Build = enum { none, zig, cargo };

pub const Task = struct {
    label: []const u8,
    command: []const u8,
    args: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,

    pub fn clone(self: Task, a: Allocator) !Task {
        const args = try a.alloc([]const u8, self.args.len);
        for (args, self.args) |*out, arg| out.* = try a.dupe(u8, arg);
        return .{
            .label = try a.dupe(u8, self.label),
            .command = try a.dupe(u8, self.command),
            .args = args,
            .cwd = if (self.cwd) |dir| try a.dupe(u8, dir) else null,
        };
    }
};

pub const Status = enum {
    idle,
    restricted,
    no_source,
    disabled,
    invalid,
    preparing,
    building,
    build_failed,
    build_missing,
    server_waiting,
    server_failed,
    server_missing,
    server_timeout,
    server_port_in_use,
    server_url_invalid,
    adapter_missing,
    missing,
    changed,
    incompatible,
    unverified,
    starting,
    running,
    breakpoint,
    paused,
    stopped,
    ended,
    timed_out,
    tcp_timed_out,
    failed,
    docs_failed,
    picker_failed,
    invalid_target_selection,
    invalid_tool_selection,
    invalid_directory_selection,
    config_failed,
    profile_saved,
    profile_deleted,
    profile_changed,
    profile_name_taken,
    profile_save_failed,
    profile_draft,
    profile_server_missing,
    attach_failed,
    detach_failed,

    pub fn finished(self: Status) bool {
        return switch (self) {
            .missing, .adapter_missing, .build_missing, .build_failed, .server_missing, .server_failed, .server_timeout, .server_port_in_use, .changed, .incompatible, .unverified, .stopped, .ended, .timed_out, .tcp_timed_out, .failed, .attach_failed, .detach_failed => true,
            else => false,
        };
    }
};
