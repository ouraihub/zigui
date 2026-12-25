//! Owns one debug or build session and its retained input.
const std = @import("std");
const contract = @import("autocode_debugger_trace");
const launch = @import("../../platform/windows/debugger/launch.zig");
const build = @import("../../platform/windows/debugger/build.zig");
const Runtime = @import("../../lsp/server/launch.zig").Runtime;
const Session = @import("../../platform/windows/debugger/session.zig").Session;
const Task = contract.session.Task;

pub const Slot = struct {
    prep: launch.Preparation,
    title: []const u8,
    kind: contract.session.Build,
    configured: bool = false,
    standalone: ?Task = null,
    server: ?Task = null,
    server_port: ?u16 = null,
    task: ?*build.Run = null,
    build_state: build.Snapshot = .{},
    session: ?Session = null,
    checking_launch: bool = false,
    ready: bool = false,
    status: contract.session.Status = .preparing,
    inspection: contract.inspection.Snapshot = .{},

    pub fn pending(slot: *const Slot) bool {
        return slot.session == null and (slot.task != null or slot.checking_launch or slot.ready);
    }

    pub fn start(slot: *Slot, runtime: Runtime) !void {
        // Browser launch must validate the adapter before starting the server.
        if (slot.kind == .none and slot.standalone == null) return slot.checkLaunch(runtime);
        return slot.startTask(runtime);
    }

    pub fn startTask(slot: *Slot, runtime: Runtime) !void {
        const p = &slot.prep;
        slot.task = try build.Run.start(.{
            .gpa = p.gpa,
            .io = p.io,
            .env = runtime.env,
            .config = runtime.config,
            .exe = runtime.exe,
            .root = p.root,
            .root_inode = p.inode,
            .kind = slot.kind,
            .task = slot.standalone orelse slot.server,
            .server_port = slot.server_port,
            .waker = p.waker,
        });
    }

    pub fn checkLaunch(slot: *Slot, runtime: Runtime) !void {
        const p = &slot.prep;
        p.done.store(false, .monotonic);
        p.thread = try std.Thread.spawn(.{}, launch.Preparation.run, .{ p, runtime });
        slot.checking_launch = true;
        slot.status = .preparing;
    }

    /// Advances a launch after the host revalidates the workspace and source.
    pub fn advance(slot: *Slot, runtime: Runtime, trace_enabled: bool) !void {
        slot.ready = false;
        if (slot.task) |task| {
            switch (task.snapshot().status) {
                .ready => {
                    task.begin();
                    slot.status = if (slot.server != null) .server_waiting else .building;
                    return;
                },
                .serving => {},
                else => return,
            }
        } else if (slot.server != null) {
            return slot.startTask(runtime);
        }
        const plan = try slot.prep.result;
        slot.session = .{ .p = &slot.prep, .plan = plan };
        errdefer slot.session = null;
        const session = &slot.session.?;
        session.log.setEnabled(slot.prep.io, trace_enabled);
        session.thread = try std.Thread.spawn(.{}, Session.run, .{session});
        slot.status = .starting;
    }

    pub fn release(slot: *Slot) void {
        if (slot.task) |task| task.cancel();
        if (slot.session) |*session| session.join();
        slot.session = null;
        if (slot.task) |task| task.deinit();
        slot.task = null;
        if (slot.checking_launch) slot.prep.thread.join();
        slot.checking_launch = false;
        slot.ready = false;
        slot.inspection.clearStopped();
    }

    /// Returns true when the build finished successfully.
    pub fn refreshTask(slot: *Slot) bool {
        const task = slot.task orelse return false;
        slot.build_state = task.snapshot();
        const state = &slot.build_state;
        slot.status = switch (state.status) {
            .checking => .preparing,
            .ready => .preparing,
            .running => if (slot.server != null) .server_waiting else .building,
            .serving => if (slot.session == null) .preparing else slot.status,
            .succeeded => if (slot.standalone != null) .ended else .preparing,
            .canceled => .stopped,
            .missing => if (slot.server != null) .server_missing else .build_missing,
            .changed => .changed,
            .failed => if (slot.server != null) switch (state.failure orelse error.ServerExited) {
                error.ServerTimedOut => .server_timeout,
                error.ServerPortInUse => .server_port_in_use,
                else => .server_failed,
            } else .build_failed,
        };
        slot.ready = slot.session == null and (state.status == .ready or state.status == .serving);
        switch (state.status) {
            .succeeded, .canceled, .missing, .changed, .failed => {
                if (state.exit_code) |code| if (code != 0 or slot.server != null) {
                    var text: [64]u8 = undefined;
                    state.inspection.output(std.fmt.bufPrint(&text, "Process exited with code {d}", .{code}) catch unreachable);
                };
                if (state.errorMessage().len != 0) state.inspection.output(state.errorMessage());
                task.deinit();
                slot.task = null;
                return state.status == .succeeded;
            },
            else => return false,
        }
    }

    pub fn destroy(slot: *Slot, a: std.mem.Allocator) void {
        slot.release();
        if (slot.prep.attach) |*selection| selection.deinit(a);
        slot.prep.arena.deinit();
        a.destroy(slot);
    }
};
