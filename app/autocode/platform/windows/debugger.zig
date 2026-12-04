//! Owns local sessions started by explicit commands in a trusted workspace.
const std = @import("std");
const Workbench = @import("../../workbench.zig").Workbench;
const View = @import("autocode_shell").Debugger;
const trust = @import("../../workspace_trust.zig");
const privacy = @import("../../workspace_private.zig");
const files = @import("autocode_project").editor_file;
const store = @import("debugger_breakpoints.zig");
const E = @import("autocode_settings_contract").editor;

const Session = @import("debugger_session.zig").Session;
const Slot = @import("debugger_slot.zig").Slot;
const picker = @import("debugger_picker.zig");
const paths = @import("debugger_paths.zig");
const catalog = @import("debugger_catalog.zig");
const processes = @import("debugger_processes.zig");

pub const Host = struct {
    slots: [View.max_sessions]?*Slot = @splat(null),
    active: ?usize = null,
    notice: ?View.Status = null,
    line_key: ?[32]u8 = null,
    line_persisted: bool = false,
    launcher: picker.State = .{},

    pub fn beforeFrame(self: *Host, app: *Workbench) void {
        const view = &app.shell.debugger;
        const root = trust.executionRoot(app);
        view.launcher.allowed = root != null and app.language.runtime != null;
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
        view.can_rerun = !pending and if (slot) |s| s.session == null and s.prep.attach == null and currentSource(app, s) else false;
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
        if (slot.task != null and slot.refreshTask() and slot.standalone == null and currentSource(app, slot)) {
            slot.checkLaunch(app.language.runtime.?) catch {
                slot.status = .failed;
            };
        }
        if (slot.session) |*session| {
            const state = session.snapshot();
            slot.status = state.status;
            slot.inspection = state.inspection;
            session.log.setEnabled(app.io, view.trace.enabled);
            if (active and view.trace.enabled) view.trace.count = session.log.snapshot(app.io, &view.trace.entries).len;
            if (state.done or (slot.prep.attach == null and state.deadline != 0 and GetTickCount64() >= state.deadline)) {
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
                slot.status = .preparing;
                slot.ready = true;
            } else |err| slot.status = failureForSession(err);
        }
    }

    pub fn afterFrame(self: *Host, app: *Workbench) void {
        const view = &app.shell.debugger;
        defer view.request = null;
        defer view.select = null;
        defer view.launcher.choice = null;
        if (!view.open) self.launcher.clear(app);
        if (!view.open) return;
        if (view.select) |at| {
            if (at < self.slots.len and self.slots[at] != null and !self.hasPending()) {
                self.active = at;
                self.notice = null;
                app.window.waker().wake();
            }
            return;
        }
        const request = view.request orelse {
            self.launcher.sync(app, if (view.can_rerun and self.selected().?.standalone == null) self.selected().?.title else null);
            if (self.selected()) |slot| if (slot.ready) self.startPrepared(app, slot);
            return;
        };
        if (request == .docs) {
            @import("links.zig").open(app.allocator, "https://zed.dev/docs/debugger") catch { self.notice = .docs_failed; };
            app.window.waker().wake();
            return;
        }
        self.notice = null;
        view.launcher.notice = null;
        defer app.window.waker().wake();
        switch (request) {
            .pick_target, .pick_runtime, .pick_cwd => {
                paths.pick(app, switch (request) { .pick_target => .target, .pick_runtime => .runtime, else => .cwd }) catch |err| {
                    view.launcher.notice = failureForSession(err);
                };
                return;
            },
            .edit_scenarios, .edit_tasks => {
                picker.editConfig(app, request == .edit_scenarios) catch {
                    if (view.setup) view.launcher.notice = .config_failed else self.notice = .config_failed;
                    return;
                };
                view.setup = false;
                return;
            },
            .refresh_processes => {
                self.launcher.clear(app);
                self.launcher.sync(app, null);
                return;
            },
            .launcher_choice => {
                self.choose(app) catch |err| {
                    view.launcher.notice = failureForSession(err);
                    return;
                };
                view.setup = false;
                return;
            },
            else => {},
        }
        if (request == .prepare or request == .rerun) {
            self.prepare(app, request == .rerun, .manual) catch |err| {
                if (request == .prepare) {
                    view.setup = true;
                    view.launcher.notice = failureForSession(err);
                } else self.notice = failureForSession(err);
            };
            return;
        }
        const slot = self.selected() orelse return;
        switch (request) {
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

    fn startPrepared(_: *Host, app: *Workbench, slot: *Slot) void {
        const view = &app.shell.debugger;
        // Failed revalidation may revoke trust and free every slot.
        if (!trust.validateExecutionRoot(app)) return;
        if (!currentSource(app, slot)) {
            slot.release();
            slot.status = .changed;
            return;
        }
        slot.ready = false;
        if (slot.task) |task| {
            task.begin();
            slot.status = .building;
            view.show_build = true;
            view.take_terminal = slot.standalone == null;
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
        if (p.line != 0) store.save(app, p.source, p.line) catch {
            view.breakpoint_store_failed = true;
        };
        slot.status = .starting;
    }

    pub fn stop(self: *Host, app: *Workbench) void {
        const view = &app.shell.debugger;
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
        self.launcher.clear(app);
        if (view.target) |*target| target.setText("") catch {};
        if (view.line) |*line| line.setText("") catch {};
        if (view.cwd) |*cwd| cwd.setText("") catch {};
        view.stop_on_entry = false;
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

    const Input = union(enum) { manual, scenario: catalog.Scenario, task: catalog.Task, attach: processes.Entry };

    fn choose(self: *Host, app: *Workbench) !void {
        const view = &app.shell.debugger;
        const state = &view.launcher;
        if (!view.setup or self.launcher.mode != state.mode) return error.InvalidInput;
        const index = state.choice orelse return error.InvalidInput;
        if (index >= state.rows.len) return error.InvalidInput;
        switch (state.mode) {
            .debug => if (state.has_history and index == 0) try self.prepare(app, true, .manual) else {
                const scenario = self.launcher.entries.?.scenarios[index - @intFromBool(state.has_history)];
                try self.prepare(app, false, .{ .scenario = scenario });
            },
            .run => try self.prepare(app, false, .{ .task = self.launcher.entries.?.tasks[index] }),
            .attach => try self.prepare(app, false, .{ .attach = self.launcher.running.?[state.rows[index].index.?] }),
            .launch => return error.InvalidInput,
        }
        view.lower = .console;
        view.expanded = false;
    }

    fn prepare(self: *Host, app: *Workbench, rerun: bool, input: Input) !void {
        const runtime = app.language.runtime orelse return error.Restricted;
        if (self.hasPending() or !trust.validateExecutionRoot(app)) return error.Restricted;
        const root = trust.executionRoot(app) orelse return error.Restricted;
        const view = &app.shell.debugger;
        const previous = if (rerun) self.selected() orelse return error.InvalidInput else null;
        if (previous) |slot| if (slot.session != null or !currentSource(app, slot)) return error.Restricted;
        const at = if (rerun) self.active.? else self.available() orelse return error.Restricted;
        const source = if (previous) |s| s.prep.source else switch (input) {
            .manual => sourcePath(app) orelse return error.InvalidInput,
            .scenario => |scenario| scenario.source orelse if (scenario.adapter == .python) scenario.program else "",
            else => "",
        };
        const adapter = if (previous) |s| s.prep.adapter else switch (input) {
            .scenario => |scenario| scenario.adapter,
            .attach => view.launcher.attach_adapter orelse return error.AttachUnsupported,
            else => view.adapter,
        };
        const entered = if (view.target) |*field| std.mem.trim(u8, field.text(), " \t") else "";
        const target = if (previous) |s| s.prep.target else switch (input) {
            .manual => if (adapter == .python and entered.len == 0) source else entered,
            .scenario => |scenario| scenario.program,
            else => "",
        };
        const task = if (previous) |s| s.standalone else if (input == .task) input.task else null;
        const configured = if (previous) |s| s.configured else input != .manual;
        const policy: picker.Policy = .{ .app = app };
        const cwd = if (previous) |s| s.prep.cwd else switch (input) {
            .scenario => |scenario| scenario.cwd orelse "",
            .manual => if (view.cwd) |*field| std.mem.trim(u8, field.text(), " \t") else "",
            else => "",
        };
        if (!policy.permits(source) or !policy.permits(target) or !policy.permits(cwd) or
            (task != null and !policy.permits(task.?.cwd orelse ""))) return error.Restricted;
        if (source.len != 0 and !adapterAllowed(app, source, adapter)) return error.AdapterDisabled;
        const executable = if (previous) |s| s.prep.executable else switch (adapter) {
            .python => if (view.python_executable) |*field| std.mem.trim(u8, field.text(), " \t") else "",
            .dotnet => if (view.netcoredbg_executable) |*field| std.mem.trim(u8, field.text(), " \t") else "",
            else => "",
        };
        const line = if (previous) |s| s.prep.line else blk: {
            if (input == .scenario) break :blk input.scenario.breakpoint orelse 0;
            if (input != .manual) break :blk 0;
            const text = if (view.line) |*field| field.text() else "";
            if (text.len == 0) break :blk 0;
            for (text) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidInput;
            break :blk std.fmt.parseInt(u31, text, 10) catch return error.InvalidInput;
        };
        if ((line != 0 and source.len == 0) or
            (target.len != 0 and !paths.validTarget(adapter, target)) or
            (task == null and input != .attach and target.len == 0)) return error.InvalidInput;
        const slot = try app.allocator.create(Slot);
        errdefer app.allocator.destroy(slot);
        slot.* = .{
            .prep = .{
                .arena = .init(app.allocator), .gpa = app.allocator, .io = app.io,
                .waker = app.window.waker(), .inode = app.workspace_trust.inode,
                .root = undefined, .source = undefined, .target = undefined, .line = line,
                .adapter = adapter,
                .stop_on_entry = if (previous) |s| s.prep.stop_on_entry else switch (input) {
                    .manual => view.stop_on_entry,
                    .scenario => |scenario| scenario.stop_on_entry,
                    else => false,
                },
                .granularity = app.config.editor.choice(E.debugger.SteppingGranularity, .debugger_stepping_granularity, null),
                .tcp_timeout = if (adapter == .llvm and (if (previous) |s| s.prep.tcp_timeout != null else view.tcp)) @intFromFloat(app.config.editor.number(.debugger_timeout, null)) else null,
            },
            .title = undefined,
            .kind = if (previous) |s| s.kind else if (input == .manual and adapter.native()) view.build else .none,
            .configured = configured,
        };
        errdefer slot.prep.arena.deinit();
        const a = slot.prep.arena.allocator();
        slot.prep.root = try a.dupe(u8, root);
        slot.prep.source = try a.dupe(u8, source);
        slot.prep.target = try a.dupe(u8, target);
        slot.prep.executable = try a.dupe(u8, executable);
        slot.prep.cwd = try a.dupe(u8, cwd);
        const args = if (previous) |s| s.prep.args else if (input == .scenario) input.scenario.args else &.{};
        slot.prep.args = try cloneArgs(a, args);
        if (task) |spec| slot.standalone = .{
            .label = try a.dupe(u8, spec.label),
            .command = try a.dupe(u8, spec.command),
            .args = try cloneArgs(a, spec.args),
            .cwd = if (spec.cwd) |dir| try a.dupe(u8, dir) else null,
        };
        if (input == .attach) {
            const copy = try a.dupe(u8, input.attach.path);
            const relative = paths.workspaceRelative(root, copy) orelse return error.Restricted;
            if (!policy.permits(relative)) return error.Restricted;
            slot.prep.attach = try processes.select(app.allocator, app.io, root, slot.prep.inode, input.attach);
            slot.prep.target = relative;
        }
        errdefer if (slot.prep.attach) |*selection| selection.deinit(app.allocator);
        slot.title = if (previous) |s| try a.dupe(u8, s.title) else switch (input) {
            .scenario => |spec| try a.dupe(u8, spec.label),
            .task => slot.standalone.?.label,
            .attach => |entry| try a.print("{s} · PID {d}", .{ std.Io.Dir.path.basename(entry.path), entry.pid }),
            .manual => try a.print("{s} ({s})", .{ std.Io.Dir.path.basename(target), adapter.label() }),
        };
        try slot.start(runtime);
        if (self.slots[at]) |old| old.destroy(app.allocator);
        self.slots[at] = slot;
        self.active = at;
    }
};

fn cloneArgs(a: std.mem.Allocator, args: []const []const u8) ![]const []const u8 {
    const copy = try a.alloc([]const u8, args.len);
    for (args, copy) |arg, *dest| dest.* = try a.dupe(u8, arg);
    return copy;
}

fn sourcePath(app: *const Workbench) ?[]const u8 {
    const path = app.selected orelse return null;
    if (app.shell.workspace.preview != .lines or app.shell.workspace.linked_preview or app.shell.workspace.edit_dirty or privacy.private(app.config.general, path) or
        !files.validRelative(path) or app.config.matchLanguage(path) == null) return null;
    return path;
}

fn valid(app: *const Workbench, slot: *const Slot) bool {
    const p = &slot.prep;
    const root = trust.executionRoot(app) orelse return false;
    const policy: picker.Policy = .{ .app = app };
    return app.language.runtime != null and app.workspace_trust.inode == p.inode and std.mem.eql(u8, root, p.root) and
        (p.source.len == 0 or adapterAllowed(app, p.source, p.adapter)) and policy.permits(p.source) and policy.permits(p.target) and
        policy.permits(p.cwd) and (slot.standalone == null or policy.permits(slot.standalone.?.cwd orelse ""));
}

fn currentSource(app: *const Workbench, slot: *const Slot) bool {
    if (!valid(app, slot)) return false;
    if (!slot.configured) return std.mem.eql(u8, sourcePath(app) orelse return false, slot.prep.source);
    if (slot.prep.source.len == 0) return true;
    const index = app.editor.find(slot.prep.source) orelse return true;
    const buffer = &app.editor.buffers.items[index];
    return !buffer.dirty and buffer.revision == buffer.value.revision;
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

pub fn failureForSession(err: anyerror) View.Status {
    return switch (err) {
        error.Restricted => .restricted,
        error.AdapterDisabled => .disabled,
        error.AdapterNotFound => .adapter_missing,
        error.InvalidInput, error.InvalidExecutable => .invalid,
        error.FileNotFound => .missing,
        error.ExecutableChanged, error.WorkspaceChanged, error.DebugTargetChanged => .changed,
        error.DialogFailed => .picker_failed,
        error.InvalidTargetSelection => .invalid_target_selection,
        error.InvalidToolSelection => .invalid_tool_selection,
        error.InvalidDirectorySelection => .invalid_directory_selection,
        error.AttachUnsupported, error.IncompatibleAdapter => .incompatible,
        error.AttachFailed => .attach_failed,
        error.AttachDetachFailed => .detach_failed,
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
    _ = paths;
    _ = catalog;
}
