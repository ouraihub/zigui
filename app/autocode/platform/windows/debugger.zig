//! Explicit one-run approval for one local LLDB DAP session. No workspace configuration is executed.
const std = @import("std");
const base = @import("zigui_base");
const proc = @import("zigui_proc");
const Workbench = @import("../../workbench.zig").Workbench;
const View = @import("autocode_shell").Debugger;
const trust = @import("../../workspace_trust.zig");
const privacy = @import("../../workspace_private.zig");
const launch = @import("../../lsp/launch.zig");
const uri = @import("../../lsp/uri.zig");
const files = @import("autocode_project").editor_file;
const wire = @import("debugger_protocol.zig");
const Io = std.Io;
const Dir = Io.Dir;
const w = std.os.windows;
const Runtime = @import("../../lsp/controller.zig").Runtime;
const adapter_command = "lldb-dap";
const adapter_option = "--no-lldbinit";
const operation_ms: u64 = 15_000;
const disconnect_ms: u64 = 600;

pub const Host = struct {
    preparation: ?*Preparation = null,
    session: ?Session = null,

    pub fn beforeFrame(self: *Host, app: *Workbench) void {
        const view = &app.shell.debugger;
        const root = trust.executionRoot(app);
        const source = if (root != null) sourcePath(app) else null;
        const eligible = app.language.runtime != null and if (source) |path| adapterAllowed(app, path) else false;
        view.eligible = eligible;
        view.source = source;
        view.deadline = null;
        if (self.preparation) |p| {
            if (root == null or app.workspace_trust.inode != p.inode or !std.mem.eql(u8, root.?, p.root) or
                !adapterAllowed(app, p.source) or privacy.private(app.config.general, p.source) or
                privacy.private(app.config.general, p.target))
            {
                self.stop(app);
            } else if (self.session) |*session| {
                const state = session.snapshot();
                view.status = state.status;
                if (state.done or (state.deadline != 0 and GetTickCount64() >= state.deadline)) {
                    const status: View.Status = if (state.done) state.status else if (state.stopping) .stopped else .timed_out;
                    self.release(app);
                    view.status = status;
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
                    view.status = failure(err);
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
                    view.status = failure(err);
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
            .continue_target => if (self.session) |*session| session.continueTarget(),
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
    }

    fn release(self: *Host, app: *Workbench) void {
        app.shell.debugger.approval = null;
        if (self.session) |*session| session.join();
        self.session = null;
        if (self.preparation) |p| {
            p.thread.join();
            p.arena.deinit();
            app.allocator.destroy(p);
        }
        self.preparation = null;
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

fn failure(err: anyerror) View.Status {
    return switch (err) {
        error.Restricted => .restricted,
        error.InvalidInput => .invalid,
        error.FileNotFound => .missing,
        error.ExecutableChanged, error.WorkspaceChanged => .changed,
        error.IncompatibleAdapter => .incompatible,
        error.UnverifiedBreakpoint => .unverified,
        else => .failed,
    };
}

const Plan = struct { adapter: launch.Candidate, target: launch.Candidate, source: []const u8, details: []const u8, env: std.process.Environ.Map };

const Preparation = struct {
    arena: std.heap.ArenaAllocator = undefined,
    gpa: std.mem.Allocator,
    io: Io,
    waker: base.Waker,
    inode: Io.File.INode,
    root: []const u8,
    source: []const u8,
    target: []const u8,
    line: u31,
    thread: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror!Plan = error.InvalidInput,

    fn run(self: *Preparation, runtime: Runtime) void {
        self.result = self.prepare(runtime);
        self.done.store(true, .release);
        self.waker.wake();
    }

    fn pinRoot(self: *const Preparation) !Dir {
        const dir = try Dir.openDirAbsolute(self.io, self.root, .{ .follow_symlinks = false });
        errdefer dir.close(self.io);
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const info = try dir.stat(self.io);
        if (info.kind != .directory or info.inode != self.inode or !std.mem.eql(u8, self.root, buffer[0..try dir.realPath(self.io, &buffer)]))
            return error.WorkspaceChanged;
        return dir;
    }

    fn prepare(self: *Preparation, runtime: Runtime) !Plan {
        const a = self.arena.allocator();
        const dir = try self.pinRoot();
        defer dir.close(self.io);
        const root = uri.localPath(self.root) orelse return error.InvalidInput;
        const src = try files.read(a, self.io, root, self.source);
        defer a.free(src.bytes);
        if (self.line > 1 + std.mem.count(u8, src.bytes, "\n")) return error.InvalidInput;
        const source = try localJoin(a, root, self.source);
        const target_path = try localJoin(a, self.root, self.target);
        const adapter = try launch.resolve(a, self.io, runtime.env, runtime.config, runtime.exe, adapter_command);
        const target = try launch.resolve(a, self.io, runtime.env, runtime.config, runtime.exe, target_path);
        if (!uri.within(self.root, target.path) or !w.eqlIgnoreCaseWtf8(target.path, target_path) or
            uri.within(self.root, adapter.path) or !std.unicode.utf8ValidateSlice(adapter.path) or
            !std.unicode.utf8ValidateSlice(target.path)) return error.InvalidInput;
        // Nothing from the workbench environment (including PATH) is passed through to the adapter
        // except the Windows system and temporary directory needed by the local toolchain.
        var env = std.process.Environ.Map.init(a);
        for ([_][]const u8{ "SystemRoot", "WINDIR", "TEMP", "TMP" }) |name| {
            if (runtime.env.get(name)) |value| try env.put(name, value);
        }
        const details = try std.fmt.allocPrint(a, "Adapter: {s}\nArgument: {s}\nSHA-256: {s}\n\nTarget: {s}\nSHA-256: {s}\n\nWorking directory: {s}\nBreakpoint: {s}:{d}", .{
            adapter.path,                              adapter_option, std.fmt.bytesToHex(adapter.sha256, .lower), target.path,
            std.fmt.bytesToHex(target.sha256, .lower), root,           source,                                     self.line,
        });
        return .{ .adapter = adapter, .target = target, .source = source, .details = details, .env = env };
    }
};

fn localJoin(a: std.mem.Allocator, root: []const u8, relative: []const u8) ![]const u8 {
    const path = try Dir.path.join(a, &.{ root, relative });
    std.mem.replaceScalar(u8, path, '/', '\\');
    return path;
}

const Session = struct {
    p: *const Preparation,
    plan: Plan,
    thread: std.Thread = undefined,
    mutex: Io.Mutex = .init,
    job: ?*proc.Child = null,
    canceled: bool = false,
    stopping: bool = false,
    resume_thread: ?u32 = null,
    paused_thread: ?u32 = null,
    progress: Progress = .{ .status = .starting },

    const Progress = struct { status: View.Status, done: bool = false, stopping: bool = false, deadline: u64 = 0 };

    fn snapshot(self: *Session) Progress {
        self.mutex.lockUncancelable(self.p.io);
        defer self.mutex.unlock(self.p.io);
        return self.progress;
    }

    fn continueTarget(self: *Session) void {
        self.mutex.lockUncancelable(self.p.io);
        defer self.mutex.unlock(self.p.io);
        if (self.stopping or self.canceled) return;
        self.resume_thread = self.paused_thread;
        self.paused_thread = null;
    }

    fn disconnect(self: *Session) void {
        self.mutex.lockUncancelable(self.p.io);
        defer self.mutex.unlock(self.p.io);
        if (self.stopping or self.canceled) return;
        self.stopping = true;
        self.progress.stopping = true;
        self.progress.deadline = GetTickCount64() + disconnect_ms;
    }

    fn join(self: *Session) void {
        self.mutex.lockUncancelable(self.p.io);
        self.canceled = true;
        if (self.job) |child| child.terminate();
        self.mutex.unlock(self.p.io);
        self.thread.join();
    }

    fn run(self: *Session) void {
        const status = self.drive() catch |err| failure(err);
        self.mutex.lockUncancelable(self.p.io);
        self.progress = .{ .status = if (self.stopping) .stopped else status, .done = true };
        self.mutex.unlock(self.p.io);
        self.p.waker.wake();
    }

    fn spawn(self: *Session) !proc.Child {
        const p = self.p;
        const approved = self.plan.adapter;
        const adapter_pin = try launch.verified(p.gpa, p.io, approved.path, approved.sha256);
        defer adapter_pin.close(p.io);
        self.mutex.lockUncancelable(p.io);
        defer self.mutex.unlock(p.io);
        if (self.canceled or self.stopping) return error.Canceled;
        return proc.Child.spawn(p.gpa, .{
            .argv = &.{ approved.path, adapter_option },
            .env = &self.plan.env,
            .cwd = Dir.path.dirname(approved.path) orelse return error.InvalidInput,
        });
    }

    fn drive(self: *Session) !View.Status {
        const p = self.p;
        const plan = self.plan;
        self.publish(.starting, null, true);
        const root_pin = try p.pinRoot();
        defer root_pin.close(p.io);
        var target_pin: ?Io.File = try launch.verified(p.gpa, p.io, plan.target.path, plan.target.sha256);
        defer if (target_pin) |pin| pin.close(p.io);
        var child = try self.spawn();
        defer child.deinit();
        self.mutex.lockUncancelable(p.io);
        self.job = &child;
        const canceled = self.canceled;
        self.mutex.unlock(p.io);
        var stderr: ?std.Thread = null;
        defer {
            self.mutex.lockUncancelable(p.io);
            child.terminate();
            self.job = null;
            self.mutex.unlock(p.io);
            if (stderr) |thread| thread.join();
            _ = child.waitTimeout(disconnect_ms) catch null;
        }
        if (canceled) return .stopped;
        stderr = try std.Thread.spawn(.{}, drainStderr, .{ p.io, child.stderrFile() });
        var rx_buffer: [8192]u8 = undefined;
        var tx_buffer: [4096]u8 = undefined;
        var rx = child.stdoutFile().readerStreaming(p.io, &rx_buffer);
        var tx = child.stdinFile().?.writerStreaming(p.io, &tx_buffer);
        const scratch = try p.gpa.alloc(u8, wire.max_body);
        defer p.gpa.free(scratch);
        var frames = proc.StdioReader.init(&rx.interface, scratch);
        try wire.initialize(p.gpa, &tx.interface);
        var startup: wire.Startup = .{};
        var next: u32 = wire.first_continue;
        var continuing: ?u32 = null;
        var stop_sent = false;
        var paused: ?struct { thread: u32, breakpoint: bool } = null;
        while (true) {
            self.mutex.lockUncancelable(p.io);
            const stop = self.stopping;
            const cancel = self.canceled;
            const resume_thread = self.resume_thread;
            self.resume_thread = null;
            self.mutex.unlock(p.io);
            if (cancel) return .stopped;
            if (stop and !stop_sent) {
                try wire.send(p.gpa, &tx.interface, next, "disconnect", .{ .terminateDebuggee = true });
                stop_sent = true;
            } else if (!stop and resume_thread != null and continuing == null) {
                if (next >= std.math.maxInt(i32)) return error.InvalidDapMessage;
                continuing = next;
                next += 1;
                paused = null;
                self.publish(.running, null, true);
                try wire.send(p.gpa, &tx.interface, continuing.?, "continue", .{ .threadId = resume_thread.? });
            }
            // A single worker owns both directions. Peek only at frame boundaries so Stop
            // and Continue can be dispatched while a healthy adapter is idle. A partial
            // frame or blocked write is interrupted when the host closes the Job Object.
            if (rx.interface.bufferedLen() == 0) {
                var bytes: u32 = 0;
                if (!PeekNamedPipe(child.stdoutFile().handle, null, 0, null, &bytes, null).toBool()) return error.AdapterExited;
                if (bytes == 0) {
                    if (try child.waitTimeout(0) != null) return error.AdapterExited;
                    try p.io.sleep(.fromMilliseconds(25), .awake);
                    continue;
                }
            }
            const payload = try frames.next() orelse return error.AdapterExited;
            const parsed = try std.json.parseFromSlice(std.json.Value, p.gpa, payload, .{ .max_value_len = wire.max_body });
            defer parsed.deinit();
            const message = try wire.decode(parsed.value);
            if (stop_sent) {
                if (message == .ended or (message == .response and message.response.id == next)) return .stopped;
                continue;
            }
            const step = try startup.accept(message);
            switch (step) {
                .launch => {
                    const confirmed = try p.pinRoot();
                    defer confirmed.close(p.io);
                    self.mutex.lockUncancelable(p.io);
                    const canceled_launch = self.canceled or self.stopping;
                    self.mutex.unlock(p.io);
                    if (canceled_launch) continue;
                    try wire.send(p.gpa, &tx.interface, 2, "launch", .{
                        .program = uri.localPath(plan.target.path).?,
                        .cwd = uri.localPath(p.root).?,
                        .console = "internalConsole",
                        .stopOnEntry = false,
                        .disableASLR = false,
                        .disableSTDIO = true,
                        .shellExpandArguments = false,
                        .detachOnError = false,
                        // Constant host policy, not user/config/adapter-supplied commands.
                        .initCommands = .{"settings set target.load-script-from-symbol-file false"},
                    });
                },
                .breakpoint => try wire.send(p.gpa, &tx.interface, 3, "setBreakpoints", .{
                    .source = .{ .path = plan.source },
                    .breakpoints = .{.{ .line = p.line }},
                }),
                .configure => try wire.send(p.gpa, &tx.interface, 4, "configurationDone", struct {}{}),
                .ready, .ignore => {},
            }
            if (message == .response and message.response.id == 2) {
                if (target_pin) |pin| pin.close(p.io);
                target_pin = null;
            }
            if (message == .ended) return if (startup.launch_ok) .ended else error.LaunchFailed;
            if (message == .stopped) paused = .{ .thread = message.stopped.thread, .breakpoint = message.stopped.breakpoint };
            const continued = message == .response and continuing != null and message.response.id == continuing.?;
            if (continued) {
                if (!message.response.ok or !std.mem.eql(u8, message.response.command, "continue")) return error.ContinueFailed;
                continuing = null;
            }
            if (startup.configuration_ok and startup.launch_ok and continuing == null and
                (step == .ready or message == .stopped or continued))
            {
                if (paused) |at| {
                    self.publish(if (at.breakpoint) .breakpoint else .paused, at.thread, false);
                } else self.publish(.running, null, false);
            }
        }
    }

    fn publish(self: *Session, status: View.Status, thread: ?u32, waiting: bool) void {
        self.mutex.lockUncancelable(self.p.io);
        if (!self.stopping and !self.canceled) {
            self.paused_thread = thread;
            self.progress = .{ .status = status, .deadline = if (waiting) GetTickCount64() + operation_ms else 0 };
        }
        self.mutex.unlock(self.p.io);
        self.p.waker.wake();
    }
};

fn drainStderr(io: Io, file: Io.File) void {
    var scratch: [8192]u8 = undefined;
    while (true) if ((file.readStreaming(io, &.{&scratch}) catch return) == 0) return;
}

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn PeekNamedPipe(w.HANDLE, ?*anyopaque, u32, ?*u32, *u32, ?*u32) callconv(.winapi) w.BOOL;

test {
    _ = wire;
}

test "debug target accepts only ordinary workspace-relative executables" {
    const expect = std.testing.expect;
    try expect(targetPath("bin/test app.exe"));
    for ([_][]const u8{ "../app.exe", "C:/app.exe", "bin\\app.exe", "app.cmd", "app.exe:payload", "NUL.exe" }) |path|
        try expect(!targetPath(path));
}
