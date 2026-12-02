//! Explicit one-run approval for one local LLDB DAP session. No workspace configuration is executed.
const std = @import("std");
const Workbench = @import("../../workbench.zig").Workbench;
const View = @import("autocode_shell").Debugger;
const trust = @import("../../workspace_trust.zig");
const privacy = @import("../../workspace_private.zig");
const files = @import("autocode_project").editor_file;
const dap = @import("debugger_session.zig");
const Preparation = dap.Preparation;
const Session = dap.Session;
const store = @import("debugger_breakpoints.zig");
const E = @import("autocode_settings_contract").editor;
const adapter_command = "lldb-dap";

pub const Host = struct {
    preparation: ?*Preparation = null,
    session: ?Session = null,
    line_key: ?[32]u8 = null,
    line_persisted: bool = false,

    pub fn beforeFrame(self: *Host, app: *Workbench) void {
        const view = &app.shell.debugger;
        const root = trust.executionRoot(app);
        const source = if (root != null) sourcePath(app) else null;
        const eligible = app.language.runtime != null and if (source) |path| adapterAllowed(app, path) else false;
        view.eligible = eligible;
        view.source = source;
        view.deadline = null;
        view.hide_payloads = app.config.general.redact_private_values;
        view.trace.enabled = app.config.editor.flag(.debugger_log_dap_communications, null) and root != null;
        view.trace.formatted = app.config.editor.flag(.debugger_format_dap_log_messages, null);
        if (!view.trace.enabled) view.trace.count = 0;
        if (view.open and self.preparation == null) self.restoreLine(app, if (eligible) source else null);
        if (self.preparation) |p| {
            if (root == null or app.workspace_trust.inode != p.inode or !std.mem.eql(u8, root.?, p.root) or
                !adapterAllowed(app, p.source) or privacy.private(app.config.general, p.source) or
                privacy.private(app.config.general, p.target))
            {
                self.stop(app);
            } else if (self.session) |*session| {
                const state = session.snapshot();
                view.status = state.status;
                view.supports_granularity = state.supports_granularity;
                view.inspection = state.inspection;
                view.stopping = state.stopping;
                session.log.setEnabled(app.io, view.trace.enabled);
                if (view.trace.enabled) view.trace.count = session.log.snapshot(app.io, &view.trace.entries).len;
                if (state.done or (state.deadline != 0 and GetTickCount64() >= state.deadline)) {
                    const status: View.Status = if (state.done) state.status else if (state.stopping) .stopped else .timed_out;
                    self.release(app);
                    view.status = status;
                    view.stopping = false;
                }
                if (self.session != null and state.deadline != 0) view.deadline = state.deadline;
            } else if (p.done.load(.acquire)) {
                if (p.result) |plan| {
                    if (source != null and std.mem.eql(u8, source.?, p.source)) {
                        view.approval = plan.details;
                        view.status = .approval;
                    } else self.stop(app);
                } else |err| {
                    self.release(app);
                    view.status = failureForSession(err);
                }
            }
        }
        if (self.preparation == null) {
            if (root == null or app.language.runtime == null) {
                view.status = .restricted;
            } else if (source == null) {
                view.status = .no_source;
            } else if (!eligible) {
                view.status = .disabled;
            } else if (view.status == .restricted or view.status == .no_source or view.status == .disabled) {
                view.status = .idle;
            }
        }
    }

    pub fn afterFrame(self: *Host, app: *Workbench) void {
        const view = &app.shell.debugger;
        if (!view.open) {
            if (self.preparation != null and self.session == null) self.stop(app);
            view.request = null;
            return;
        }
        const request = view.request orelse return;
        view.request = null;
        switch (request) {
            .prepare => if (self.preparation == null) {
                self.prepare(app) catch |err| {
                    view.status = failureForSession(err);
                };
            },
            .approve => if (self.preparation != null and self.session == null and view.approval != null) {
                if (!trust.validateExecutionRoot(app)) return;
                const p = self.preparation orelse return;
                const source = sourcePath(app) orelse return self.stop(app);
                if (!std.mem.eql(u8, source, p.source) or !adapterAllowed(app, source) or
                    privacy.private(app.config.general, p.target)) return self.stop(app);
                const plan = p.result catch unreachable;
                self.session = .{ .p = p, .plan = plan };
                view.trace.count = 0;
                view.inspection = .{};
                view.stopping = false;
                self.session.?.log.setEnabled(app.io, view.trace.enabled);
                store.save(app, p.source, p.line) catch {
                    view.breakpoint_store_failed = true;
                };
                const s = &self.session.?;
                s.thread = std.Thread.spawn(.{}, Session.run, .{s}) catch {
                    self.session = null;
                    self.release(app);
                    view.status = .failed;
                    return;
                };
                view.approval = null;
                view.status = .starting;
            },
            .deny => {
                self.release(app);
                view.status = .denied;
            },
            .continue_target, .next, .step_in, .step_out => if (self.session) |*session| session.resumeTarget(switch (request) {
                .continue_target => .continue_target,
                .next => .next,
                .step_in => .step_in,
                .step_out => .step_out,
                else => unreachable,
            }),
            .stop => if (self.session) |*session| {
                session.disconnect();
            } else self.stop(app),
        }
        app.window.waker().wake();
    }

    pub fn stop(self: *Host, app: *Workbench) void {
        self.release(app);
        app.shell.debugger.request = null;
        app.shell.debugger.source = null;
        app.shell.debugger.deadline = null;
        app.shell.debugger.status = .idle;
        app.shell.debugger.trace.count = 0;
        app.shell.debugger.inspection = .{};
        app.shell.debugger.stopping = false;
        app.shell.debugger.setup = false;
        app.shell.debugger.breakpoint_store_failed = false;
        if (app.shell.debugger.line) |*line| line.setText("") catch {};
        self.line_key = null;
        self.line_persisted = false;
    }

    fn release(self: *Host, app: *Workbench) void {
        app.shell.debugger.approval = null;
        app.shell.debugger.inspection.clearStopped();
        if (self.session) |*session| session.join();
        self.session = null;
        if (self.preparation) |p| {
            p.thread.join();
            p.arena.deinit();
            app.allocator.destroy(p);
        }
        self.preparation = null;
    }

    fn restoreLine(self: *Host, app: *Workbench, source: ?[]const u8) void {
        const view = &app.shell.debugger;
        const key = if (source) |path| store.identity(app, path) else null;
        const persist = app.config.editor.flag(.debugger_save_breakpoints, null);
        if (std.meta.eql(key, self.line_key) and self.line_persisted == persist) return;
        self.line_key = key;
        self.line_persisted = persist;
        view.breakpoint_store_failed = false;
        if (view.line) |*line| line.setText("") catch {};
        if (!persist or key == null) return;
        const saved = store.load(app, source.?) catch {
            view.breakpoint_store_failed = true;
            return;
        };
        if (saved) |number| {
            if (view.line == null) {
                view.line = .init(app.allocator);
                view.line.?.max_bytes = 10;
                view.line.?.reject_nul = true;
            }
            var buffer: [10]u8 = undefined;
            view.line.?.setText(std.fmt.bufPrint(&buffer, "{d}", .{number}) catch unreachable) catch {
                view.breakpoint_store_failed = true;
            };
        }
    }

    fn prepare(self: *Host, app: *Workbench) !void {
        const runtime = app.language.runtime orelse return error.Restricted;
        if (!trust.validateExecutionRoot(app)) return error.Restricted;
        const root = trust.executionRoot(app) orelse return error.Restricted;
        const source = sourcePath(app) orelse return error.InvalidInput;
        if (!adapterAllowed(app, source)) return error.InvalidInput;
        const view = &app.shell.debugger;
        const target = if (view.target) |*field| field.text() else return error.InvalidInput;
        const line_text = if (view.line) |*field| field.text() else return error.InvalidInput;
        for (line_text) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidInput;
        const line = std.fmt.parseInt(u31, line_text, 10) catch return error.InvalidInput;
        if (line == 0 or !targetPath(target) or privacy.private(app.config.general, target)) return error.InvalidInput;
        const p = try app.allocator.create(Preparation);
        errdefer app.allocator.destroy(p);
        p.* = .{
            .arena = .init(app.allocator),
            .gpa = app.allocator,
            .io = app.io,
            .waker = app.window.waker(),
            .inode = app.workspace_trust.inode,
            .root = undefined,
            .source = undefined,
            .target = undefined,
            .line = line,
            .granularity = app.config.editor.choice(E.debugger.SteppingGranularity, .debugger_stepping_granularity, null),
            .tcp_timeout = if (view.tcp) @intFromFloat(app.config.editor.number(.debugger_timeout, null)) else null,
        };
        errdefer p.arena.deinit();
        const a = p.arena.allocator();
        p.root = try a.dupe(u8, root);
        p.source = try a.dupe(u8, source);
        p.target = try a.dupe(u8, target);
        p.thread = try std.Thread.spawn(.{}, Preparation.run, .{ p, runtime });
        self.preparation = p;
        view.status = .preparing;
    }
};

fn sourcePath(app: *const Workbench) ?[]const u8 {
    const path = app.selected orelse return null;
    if (app.shell.workspace.preview != .lines or app.shell.workspace.linked_preview or app.shell.workspace.edit_dirty or privacy.private(app.config.general, path) or
        !files.validRelative(path) or app.config.matchLanguage(path) == null) return null;
    return path;
}

fn adapterAllowed(app: *const Workbench, path: []const u8) bool {
    const language = app.config.matchLanguage(path) orelse return false;
    const value = app.config.editor.get(.debuggers, language.definition.name) orelse return true;
    for (value.names) |name| if (std.mem.eql(u8, name, adapter_command)) return true;
    return false;
}

fn targetPath(path: []const u8) bool {
    if (path.len == 0 or path.len > 4096 or !std.ascii.endsWithIgnoreCase(path, ".exe")) return false;
    return files.validRelative(path);
}

pub fn failureForSession(err: anyerror) View.Status {
    return switch (err) {
        error.Restricted => .restricted,
        error.InvalidInput => .invalid,
        error.FileNotFound => .missing,
        error.ExecutableChanged, error.WorkspaceChanged => .changed,
        error.IncompatibleAdapter => .incompatible,
        error.UnverifiedBreakpoint => .unverified,
        error.TcpTimeout => .tcp_timed_out,
        error.TcpUnavailable, error.TcpWrongProcess => .incompatible,
        else => .failed,
    };
}

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

test {
    _ = @import("debugger_protocol.zig");
    _ = store;
    _ = @import("debugger_log.zig");
    _ = @import("debugger_tcp.zig");
    _ = @import("debugger_inspect.zig");
}

test "debug target accepts only ordinary workspace-relative executables" {
    const expect = std.testing.expect;
    try expect(targetPath("bin/test app.exe"));
    for ([_][]const u8{ "../app.exe", "C:/app.exe", "bin\\app.exe", "app.cmd", "app.exe:payload", "NUL.exe" }) |path|
        try expect(!targetPath(path));
}
