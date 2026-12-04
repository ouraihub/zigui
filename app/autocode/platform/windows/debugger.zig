//! Owns local debug sessions and their separate one-run build and launch approvals.
const std = @import("std");
const Workbench = @import("../../workbench.zig").Workbench;
const View = @import("autocode_shell").Debugger;
const trust = @import("../../workspace_trust.zig");
const privacy = @import("../../workspace_private.zig");
const files = @import("autocode_project").editor_file;
const dap = @import("debugger_session.zig");
const Preparation = @import("debugger_launch.zig").Preparation;
const Session = dap.Session;
const store = @import("debugger_breakpoints.zig");
const E = @import("autocode_settings_contract").editor;
const build = @import("debugger_build.zig");
const Runtime = @import("../../lsp/controller.zig").Runtime;

const Slot = struct {
    prep: Preparation,
    title: []const u8,
    kind: View.Build,
    task: ?*build.Run = null,
    build_state: build.Snapshot = .{},
    session: ?Session = null,
    checking_launch: bool = false,
    status: View.Status = .preparing,
    inspection: View.Inspection.Snapshot = .{},

    fn pending(slot: *const Slot) bool {
        return slot.session == null and (slot.task != null or slot.checking_launch or slot.status == .approval);
    }

    fn start(slot: *Slot, runtime: Runtime) !void {
        const p = &slot.prep;
        if (slot.kind == .none) return slot.checkLaunch(runtime);
        slot.task = try build.Run.start(.{
            .gpa = p.gpa, .io = p.io, .env = runtime.env, .config = runtime.config, .exe = runtime.exe,
            .root = p.root, .root_inode = p.inode, .kind = slot.kind, .waker = p.waker,
        });
    }

    fn checkLaunch(slot: *Slot, runtime: Runtime) !void {
        const p = &slot.prep;
        p.done.store(false, .monotonic);
        p.thread = try std.Thread.spawn(.{}, Preparation.run, .{ p, runtime });
        slot.checking_launch = true;
        slot.status = .preparing;
    }

    fn release(slot: *Slot) void {
        if (slot.task) |task| task.deinit();
        slot.task = null;
        if (slot.session) |*session| session.join();
        slot.session = null;
        if (slot.checking_launch) slot.prep.thread.join();
        slot.checking_launch = false;
        slot.inspection.clearStopped();
    }

    fn destroy(slot: *Slot, a: std.mem.Allocator) void {
        slot.release();
        slot.prep.arena.deinit();
        a.destroy(slot);
    }
};

pub const Host = struct {
    slots: [View.max_sessions]?*Slot = @splat(null),
    active: ?usize = null,
    notice: ?View.Status = null,
    line_key: ?[32]u8 = null,
    line_persisted: bool = false,

    pub fn beforeFrame(self: *Host, app: *Workbench) void {
        const view = &app.shell.debugger;
        const root = trust.executionRoot(app);
        const source = if (root != null) sourcePath(app) else null;
        const runtime_adapter = if (source) |path| runtimeAdapter(app, path) else null;
        if (runtime_adapter) |adapter| {
            if (view.adapter != adapter) if (view.target) |*field| field.setText("") catch {};
            view.adapter = adapter;
        } else if (!view.adapter.native()) {
            if (view.target) |*field| field.setText("") catch {};
            view.adapter = .llvm;
        }
        const eligible = app.language.runtime != null and if (source) |path| adapterAllowed(app, path, view.adapter) else false;
        view.eligible = eligible;
        view.source = source;
        view.deadline = null;
        view.approval = null;
        view.review_build = false;
        view.build_output = null;
        view.stopping = false;
        view.supports_granularity = false;
        view.inspection = .{};
        view.hide_payloads = app.config.general.redact_private_values;
        view.trace.enabled = app.config.editor.flag(.debugger_log_dap_communications, null) and root != null;
        view.trace.formatted = app.config.editor.flag(.debugger_format_dap_log_messages, null);
        view.trace.count = 0;
        view.sessions = @splat(.{});
        var pending = false;
        for (&self.slots, 0..) |*entry, at| {
            const slot = entry.* orelse continue;
            if (!valid(app, slot)) {
                slot.destroy(app.allocator);
                entry.* = null;
                if (self.active == at) self.active = null;
                continue;
            }
            const active = self.active == at;
            if (slot.pending() and (!view.open or !currentSource(app, slot))) {
                slot.release();
                slot.status = .stopped;
            }
            self.refresh(app, slot, active);
            view.sessions[at] = .{ .title = slot.title, .status = slot.status };
            pending = pending or slot.pending();
        }
        const slot = self.selected();
        view.selected = self.active;
        view.can_create = !pending and self.available() != null;
        view.can_rerun = !pending and if (slot) |s| s.session == null and currentSource(app, s) else false;
        if (view.open and !pending) self.restoreLine(app, if (eligible) source else null);
        if (slot) |s| {
            view.status = s.status;
            view.inspection = s.inspection;
            view.build_output = if (s.status == .building or s.build_state.inspection.console_count != 0) &s.build_state.inspection else null;
        } else view.status = if (root == null or app.language.runtime == null) .restricted else if (source == null) .no_source else if (!eligible) .disabled else .idle;
        if (self.notice) |status| view.status = status;
    }

    fn refresh(_: *Host, app: *Workbench, slot: *Slot, active: bool) void {
        const view = &app.shell.debugger;
        if (slot.task) |task| {
            slot.build_state = task.snapshot();
            const state = &slot.build_state;
            slot.status = switch (state.status) {
                .checking => .preparing,
                .approval => .approval,
                .running => .building,
                .succeeded => .preparing,
                .canceled => .stopped,
                .missing => .build_missing,
                .changed => .changed,
                .failed => .build_failed,
            };
            if (state.status == .approval and active) {
                view.approval = state.reviewedDetails();
                view.review_build = true;
            }
            switch (state.status) {
                .succeeded, .canceled, .missing, .changed, .failed => {
                    if (state.exit_code) |code| if (code != 0) {
                        var text: [64]u8 = undefined;
                        slot.build_state.inspection.output(std.fmt.bufPrint(&text, "Build exited with code {d}", .{code}) catch unreachable);
                    };
                    if (state.errorMessage().len != 0) slot.build_state.inspection.output(state.errorMessage());
                    task.deinit();
                    slot.task = null;
                    if (state.status == .succeeded and currentSource(app, slot)) {
                        slot.checkLaunch(app.language.runtime.?) catch { slot.status = .failed; };
                    }
                },
                else => {},
            }
        }
        if (slot.session) |*session| {
            const state = session.snapshot();
            slot.status = state.status;
            slot.inspection = state.inspection;
            session.log.setEnabled(app.io, view.trace.enabled);
            if (active and view.trace.enabled) view.trace.count = session.log.snapshot(app.io, &view.trace.entries).len;
            if (state.done or (state.deadline != 0 and GetTickCount64() >= state.deadline)) {
                slot.status = if (state.done) state.status else if (state.stopping) .stopped else .timed_out;
                slot.release();
            } else {
                if (state.deadline != 0) view.deadline = @min(view.deadline orelse state.deadline, state.deadline);
                if (active) {
                    view.stopping = state.stopping;
                    view.supports_granularity = state.supports_granularity;
                }
            }
        } else if (slot.checking_launch and slot.prep.done.load(.acquire)) {
            slot.prep.thread.join();
            slot.checking_launch = false;
            if (slot.prep.result) |_| {
                slot.status = .approval;
            } else |err| slot.status = failureForSession(err);
        }
        if (active and slot.task == null and slot.status == .approval)
            view.approval = if (slot.prep.result) |plan| plan.details else |_| null;
    }

    pub fn afterFrame(self: *Host, app: *Workbench) void {
        const view = &app.shell.debugger;
        defer view.request = null;
        defer view.select = null;
        if (!view.open) return;
        if (view.select) |at| {
            if (at < self.slots.len and self.slots[at] != null and !self.hasPending()) {
                self.active = at;
                self.notice = null;
                app.window.waker().wake();
            }
            return;
        }
        const request = view.request orelse return;
        if (request == .docs) {
            @import("links.zig").open(app.allocator, "https://zed.dev/docs/debugger") catch { self.notice = .docs_failed; };
            app.window.waker().wake();
            return;
        }
        self.notice = null;
        defer app.window.waker().wake();
        if (request == .prepare or request == .rerun) {
            self.prepare(app, request == .rerun) catch |err| { self.notice = failureForSession(err); };
            return;
        }
        const slot = self.selected() orelse return;
        switch (request) {
            .approve => self.approve(app, slot),
            .deny => {
                slot.release();
                slot.status = .denied;
            },
            .pause => if (slot.session) |*session| session.pauseTarget(),
            .continue_target, .next, .step_in, .step_out => if (slot.session) |*session| session.resumeTarget(switch (request) {
                .continue_target => .continue_target,
                .next => .next,
                .step_in => .step_in,
                .step_out => .step_out,
                else => unreachable,
            }),
            .stop => if (slot.session) |*session| session.disconnect() else if (slot.pending()) {
                slot.release();
                slot.status = .stopped;
            },
            else => unreachable,
        }
    }

    fn approve(_: *Host, app: *Workbench, slot: *Slot) void {
        const view = &app.shell.debugger;
        if (slot.status != .approval or view.approval == null or slot.session != null) return;
        // Failed revalidation may revoke trust and free every slot.
        if (!trust.validateExecutionRoot(app)) return;
        if (!currentSource(app, slot)) {
            slot.release();
            slot.status = .changed;
            return;
        }
        view.approval = null;
        if (slot.task) |task| {
            task.approve();
            slot.status = .building;
            view.show_build = true;
            view.take_terminal = true;
            return;
        }
        const p = &slot.prep;
        const plan = p.result catch return;
        slot.session = .{ .p = p, .plan = plan };
        const session = &slot.session.?;
        session.log.setEnabled(app.io, view.trace.enabled);
        session.thread = std.Thread.spawn(.{}, Session.run, .{session}) catch {
            slot.session = null;
            slot.status = .failed;
            return;
        };
        store.save(app, p.source, p.line) catch { view.breakpoint_store_failed = true; };
        slot.status = .starting;
    }

    pub fn stop(self: *Host, app: *Workbench) void {
        const view = &app.shell.debugger;
        view.approval = null;
        view.build_output = null;
        view.sessions = @splat(.{});
        view.selected = null;
        view.select = null;
        view.request = null;
        view.source = null;
        view.deadline = null;
        view.status = .idle;
        view.trace.count = 0;
        view.inspection = .{};
        view.stopping = false;
        view.setup = false;
        view.picker = false;
        view.take_terminal = false;
        view.breakpoint_store_failed = false;
        if (view.target) |*target| target.setText("") catch {};
        if (view.line) |*line| line.setText("") catch {};
        for (self.slots) |entry| if (entry) |slot| slot.destroy(app.allocator);
        self.* = .{};
    }

    fn selected(self: *const Host) ?*Slot {
        return if (self.active) |at| self.slots[at] else null;
    }

    fn hasPending(self: *const Host) bool {
        for (self.slots) |entry| if (entry) |slot| if (slot.pending()) return true;
        return false;
    }

    fn available(self: *const Host) ?usize {
        for (self.slots, 0..) |entry, at| if (entry == null) return at;
        // Reuse a finished slot, never evict a running or reviewing session.
        for (self.slots, 0..) |entry, at| if (entry.?.session == null and !entry.?.pending() and self.active != at) return at;
        return if (self.selected()) |s| (if (s.session == null and !s.pending()) self.active else null) else null;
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

    fn prepare(self: *Host, app: *Workbench, rerun: bool) !void {
        const runtime = app.language.runtime orelse return error.Restricted;
        if (self.hasPending() or !trust.validateExecutionRoot(app)) return error.Restricted;
        const root = trust.executionRoot(app) orelse return error.Restricted;
        const source = sourcePath(app) orelse return error.InvalidInput;
        const view = &app.shell.debugger;
        const previous = if (rerun) self.selected() orelse return error.InvalidInput else null;
        if (previous) |slot| if (slot.session != null or !currentSource(app, slot)) return error.Restricted;
        const at = if (rerun) self.active.? else self.available() orelse return error.Restricted;
        const adapter = if (previous) |s| s.prep.adapter else view.adapter;
        if (!adapterAllowed(app, source, adapter)) return error.AdapterDisabled;
        const entered = if (view.target) |*field| std.mem.trim(u8, field.text(), " \t") else "";
        const target = if (previous) |s| s.prep.target else if (adapter == .python and entered.len == 0) source else entered;
        const executable = if (previous) |s| s.prep.executable else switch (adapter) {
            .python => if (view.python_executable) |*field| std.mem.trim(u8, field.text(), " \t") else "",
            .dotnet => if (view.netcoredbg_executable) |*field| std.mem.trim(u8, field.text(), " \t") else "",
            else => "",
        };
        const line = if (previous) |s| s.prep.line else blk: {
            const text = if (view.line) |*field| field.text() else return error.InvalidInput;
            for (text) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidInput;
            break :blk std.fmt.parseInt(u31, text, 10) catch return error.InvalidInput;
        };
        if (line == 0 or !targetPath(adapter, target) or privacy.private(app.config.general, target)) return error.InvalidInput;
        const slot = try app.allocator.create(Slot);
        errdefer app.allocator.destroy(slot);
        slot.* = .{
            .prep = .{
                .arena = .init(app.allocator), .gpa = app.allocator, .io = app.io,
                .waker = app.window.waker(), .inode = app.workspace_trust.inode,
                .root = undefined, .source = undefined, .target = undefined, .line = line,
                .adapter = adapter,
                .granularity = app.config.editor.choice(E.debugger.SteppingGranularity, .debugger_stepping_granularity, null),
                .tcp_timeout = if (adapter == .llvm and (if (previous) |s| s.prep.tcp_timeout != null else view.tcp)) @intFromFloat(app.config.editor.number(.debugger_timeout, null)) else null,
            },
            .title = undefined, .kind = if (previous) |s| s.kind else if (adapter.native()) view.build else .none,
        };
        errdefer slot.prep.arena.deinit();
        const a = slot.prep.arena.allocator();
        slot.prep.root = try a.dupe(u8, root);
        slot.prep.source = try a.dupe(u8, source);
        slot.prep.target = try a.dupe(u8, target);
        slot.prep.executable = try a.dupe(u8, executable);
        slot.title = try a.print("{s} ({s})", .{ std.Io.Dir.path.basename(target), adapter.label() });
        try slot.start(runtime);
        if (self.slots[at]) |old| old.destroy(app.allocator);
        self.slots[at] = slot;
        self.active = at;
    }
};

fn sourcePath(app: *const Workbench) ?[]const u8 {
    const path = app.selected orelse return null;
    if (app.shell.workspace.preview != .lines or app.shell.workspace.linked_preview or app.shell.workspace.edit_dirty or privacy.private(app.config.general, path) or
        !files.validRelative(path) or app.config.matchLanguage(path) == null) return null;
    return path;
}

fn valid(app: *const Workbench, slot: *const Slot) bool {
    const p = &slot.prep;
    const root = trust.executionRoot(app) orelse return false;
    return app.language.runtime != null and app.workspace_trust.inode == p.inode and std.mem.eql(u8, root, p.root) and
        adapterAllowed(app, p.source, p.adapter) and !privacy.private(app.config.general, p.source) and !privacy.private(app.config.general, p.target);
}

fn currentSource(app: *const Workbench, slot: *const Slot) bool {
    return valid(app, slot) and std.mem.eql(u8, sourcePath(app) orelse return false, slot.prep.source);
}

fn runtimeAdapter(app: *const Workbench, path: []const u8) ?View.Adapter {
    const language = app.config.matchLanguage(path) orelse return null;
    return switch (language.definition.grammar) {
        .python => .python,
        .csharp => .dotnet,
        else => null,
    };
}

fn adapterAllowed(app: *const Workbench, path: []const u8, adapter: View.Adapter) bool {
    const language = app.config.matchLanguage(path) orelse return false;
    if (runtimeAdapter(app, path)) |required| {
        if (adapter != required) return false;
    } else if (!adapter.native()) return false;
    const value = app.config.editor.get(.debuggers, language.definition.name) orelse return true;
    for (value.names) |name| if (std.ascii.eqlIgnoreCase(name, adapter.command()) or
        std.ascii.eqlIgnoreCase(name, adapter.id()) or std.ascii.eqlIgnoreCase(name, adapter.label())) return true;
    return false;
}

fn targetPath(adapter: View.Adapter, path: []const u8) bool {
    const extension: []const u8 = switch (adapter) {
        .python => ".py",
        .dotnet => ".dll",
        else => ".exe",
    };
    if (!std.ascii.endsWithIgnoreCase(path, extension)) return false;
    return files.validRelative(path);
}

pub fn failureForSession(err: anyerror) View.Status {
    return switch (err) {
        error.Restricted => .restricted,
        error.AdapterDisabled => .disabled,
        error.AdapterNotFound => .adapter_missing,
        error.InvalidInput, error.InvalidExecutable => .invalid,
        error.FileNotFound => .missing,
        error.ExecutableChanged, error.WorkspaceChanged, error.DebugTargetChanged => .changed,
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
    try expect(targetPath(.llvm, "bin/test app.exe"));
    try expect(targetPath(.python, "examples/test app.py"));
    try expect(targetPath(.dotnet, "bin/Debug/net8.0/Demo.dll"));
    for ([_][]const u8{ "../app.exe", "C:/app.exe", "bin\\app.exe", "app.cmd", "app.exe:payload", "NUL.exe" }) |path|
        try expect(!targetPath(.llvm, path));
    try expect(!targetPath(.python, "../outside.py"));
    try expect(!targetPath(.dotnet, "bin/app.exe"));
}
