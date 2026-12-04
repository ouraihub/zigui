//! Owns one debug or build session and its retained input.
const std = @import("std");
const View = @import("autocode_shell").Debugger;
const launch = @import("debugger_launch.zig");
const build = @import("debugger_build.zig");
const Runtime = @import("../../lsp/controller.zig").Runtime;
const Session = @import("debugger_session.zig").Session;
const Task = @import("debugger_catalog.zig").Task;

pub const Slot = struct {
    prep: launch.Preparation,
    title: []const u8,
    kind: View.Build,
    configured: bool = false,
    standalone: ?Task = null,
    task: ?*build.Run = null,
    build_state: build.Snapshot = .{},
    session: ?Session = null,
    checking_launch: bool = false,
    ready: bool = false,
    status: View.Status = .preparing,
    inspection: View.Inspection.Snapshot = .{},

    pub fn pending(slot: *const Slot) bool {
        return slot.session == null and (slot.task != null or slot.checking_launch or slot.ready);
    }

    pub fn start(slot: *Slot, runtime: Runtime) !void {
        const p = &slot.prep;
        if (slot.kind == .none and slot.standalone == null) return slot.checkLaunch(runtime);
        slot.task = try build.Run.start(.{
            .gpa = p.gpa,
            .io = p.io,
            .env = runtime.env,
            .config = runtime.config,
            .exe = runtime.exe,
            .root = p.root,
            .root_inode = p.inode,
            .kind = slot.kind,
            .task = slot.standalone,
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

    pub fn release(slot: *Slot) void {
        if (slot.task) |task| task.deinit();
        slot.task = null;
        if (slot.session) |*session| session.join();
        slot.session = null;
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
            .running => .building,
            .succeeded => if (slot.standalone != null) .ended else .preparing,
            .canceled => .stopped,
            .missing => .build_missing,
            .changed => .changed,
            .failed => .build_failed,
        };
        slot.ready = state.status == .ready;
        switch (state.status) {
            .succeeded, .canceled, .missing, .changed, .failed => {
                if (state.exit_code) |code| if (code != 0) {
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
