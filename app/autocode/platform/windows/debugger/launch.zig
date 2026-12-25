//! Resolves and pins executable, target and arguments for a local DAP session.
const std = @import("std");
const base = @import("zigui_base");
const launch = @import("../../../lsp/server/launch.zig");
const uri = @import("../../../lsp/protocol/uri.zig");
const files = @import("autocode_project").editor_file;
const wire = @import("../../../features/debugger/protocol.zig");
const Trace = @import("../../../features/debugger/log.zig").Trace;
const paths = @import("../build/files.zig");
const tcp = @import("tcp.zig");
const processes = @import("processes.zig");
const Io = std.Io;
const Dir = Io.Dir;
const w = std.os.windows;
const Runtime = launch.Runtime;
const E = @import("autocode_settings_contract").editor;
const Adapter = @import("autocode_debugger_trace").session.Adapter;

pub const Plan = struct {
    adapter: launch.Candidate,
    adapter_profile: Adapter,
    target: launch.Candidate,
    runtime_exe: ?launch.Candidate,
    argv: []const []const u8,
    root: []const u8,
    cwd: []const u8,
    cwd_identity: ?u96,
    args: []const []const u8,
    stop_on_entry: bool,
    source: []const u8,
    env: std.process.Environ.Map,
    granularity: E.debugger.SteppingGranularity,
    port: ?u16,
    adapter_script: ?launch.Candidate = null,
    inspector_port: ?u16 = null,
    page_url: ?[]const u8 = null,
};

pub const Preparation = struct {
    arena: std.heap.ArenaAllocator = undefined,
    gpa: std.mem.Allocator,
    io: Io,
    waker: base.Waker,
    inode: Io.File.INode,
    root: []const u8,
    source: []const u8,
    target: []const u8,
    executable: []const u8 = "",
    adapter_script: []const u8 = "",
    inspector_port: ?u16 = null,
    page_url: ?[]const u8 = null,
    attach: ?processes.Selection = null,
    cwd: []const u8 = "",
    args: []const []const u8 = &.{},
    stop_on_entry: bool = false,
    line: u31,
    granularity: E.debugger.SteppingGranularity,
    adapter: Adapter = .llvm,
    tcp_timeout: ?u32,
    thread: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror!Plan = error.InvalidInput,

    pub fn run(self: *Preparation, runtime: Runtime) void {
        self.result = self.prepare(runtime);
        self.done.store(true, .release);
        self.waker.wake();
    }

    pub fn pinRoot(self: *const Preparation) !Dir {
        return processes.pinRoot(self.io, self.root, self.inode);
    }

    fn prepare(self: *Preparation, runtime: Runtime) !Plan {
        const a = self.arena.allocator();
        const dir = try self.pinRoot();
        defer dir.close(self.io);
        const root = uri.localPath(self.root) orelse return error.InvalidInput;
        const attach = self.attach;
        if (attach != null and !self.adapter.supports(.attach)) return error.AttachUnsupported;
        const custom_cwd = self.cwd.len != 0 and !std.mem.eql(u8, self.cwd, ".");
        if (attach != null and (custom_cwd or self.args.len != 0)) return error.InvalidInput;
        var args_size: usize = 0;
        for (self.args) |arg| {
            if (arg.len > 32767 - args_size or !std.unicode.utf8ValidateSlice(arg) or std.mem.findScalar(u8, arg, 0) != null)
                return error.InvalidInput;
            args_size += arg.len + 1;
            if (args_size > 32767) return error.InvalidInput;
        }
        const cwd = if (custom_cwd) blk: {
            if (!files.validRelative(self.cwd)) return error.InvalidInput;
            break :blk try localJoin(a, root, self.cwd);
        } else root;
        const cwd_identity = if (custom_cwd) blk: {
            var pin = try pinWorkspacePath(a, cwd, dir, true);
            defer pin.deinit(a);
            break :blk try paths.identity(pin.handle());
        } else null;
        const source = if (self.line != 0) blk: {
            const src = try files.read(a, self.io, root, self.source);
            defer a.free(src.bytes);
            if (self.line > 1 + std.mem.count(u8, src.bytes, "\n")) return error.InvalidInput;
            break :blk try localJoin(a, root, self.source);
        } else "";
        const browser_launch = self.adapter == .browser and attach == null;
        const target_path = if (attach) |selected| selected.entry.path else if (browser_launch)
            self.target
        else
            try localJoin(a, self.root, self.target);
        if (attach) |selected| try selected.recheck(self.gpa, self.io, self.root, self.inode);
        const command = if (self.executable.len == 0) self.adapter.command() else self.executable;
        if (self.executable.len != 0 and !paths.absolute(command)) return error.InvalidInput;
        const adapter = launch.resolve(a, self.io, runtime.env, runtime.config, runtime.exe, command) catch |err|
            return if (err == error.FileNotFound) error.AdapterNotFound else err;
        const target = if (attach != null) blk: {
            var pin = try self.pinAttachImage(a, target_path, dir);
            defer pin.deinit(a);
            const canonical = try paths.canonical(a, pin.handle());
            if (!w.eqlIgnoreCaseWtf8(canonical, target_path)) return error.DebugTargetChanged;
            const image = paths.asFile(pin.handle());
            if (self.adapter.native() and !processes.nativeImage(image, self.io))
                return error.AttachUnsupported;
            break :blk launch.Candidate{ .path = canonical, .sha256 = try launch.fingerprint(self.io, image) };
        } else if (self.adapter.native() or browser_launch)
            try launch.resolve(a, self.io, runtime.env, runtime.config, runtime.exe, target_path)
        else
            try self.inspectTarget(a, target_path);
        const runtime_exe = if (self.adapter == .dotnet and attach == null)
            try launch.resolve(a, self.io, runtime.env, runtime.config, runtime.exe, "dotnet")
        else
            null;
        if (runtime_exe) |host| if (uri.within(self.root, host.path)) return error.InvalidInput;
        if ((attach == null and uri.within(self.root, target.path) == browser_launch) or
            !w.eqlIgnoreCaseWtf8(target.path, target_path) or
            uri.within(self.root, adapter.path) or !std.unicode.utf8ValidateSlice(adapter.path) or
            !std.unicode.utf8ValidateSlice(target.path)) return error.InvalidInput;
        var env = std.process.Environ.Map.init(a);
        for ([_][]const u8{ "SystemRoot", "WINDIR", "TEMP", "TMP" }) |name| {
            if (runtime.env.get(name)) |value| try env.put(name, value);
        }
        // Older Windows LLDB releases open a console even for internalConsole.
        // Keep it from stealing focus while the adapter owns the debuggee.
        if (self.adapter == .llvm or self.adapter == .codelldb)
            try env.put("LLDB_LAUNCH_INFERIORS_WITHOUT_CONSOLE", "true");
        const adapter_script = if (self.adapter == .node or self.adapter == .browser) blk: {
            if (!paths.absolute(self.adapter_script) or
                !std.ascii.eqlIgnoreCase(Dir.path.basename(self.adapter_script), "dapDebugServer.js"))
                return error.AdapterNotFound;
            if (uri.within(self.root, self.adapter_script)) return error.InvalidInput;
            const script = try self.inspectTarget(a, self.adapter_script);
            if (uri.within(self.root, script.path)) return error.InvalidInput;
            break :blk script;
        } else null;
        const port = if (self.tcp_timeout != null) blk: {
            const network = try tcp.Runtime.init();
            defer network.deinit();
            break :blk try tcp.choosePort();
        } else null;
        const argv: []const []const u8 = switch (self.adapter) {
            .llvm => if (port) |number| blk: {
                var address_buffer: [40]u8 = undefined;
                break :blk try a.dupe([]const u8, &.{ adapter.path, "--no-lldbinit", "--connection", try a.dupe(u8, try tcp.address(&address_buffer, number)) });
            } else try a.dupe([]const u8, &.{ adapter.path, "--no-lldbinit" }),
            .codelldb => try a.dupe([]const u8, &.{adapter.path}),
            .python => try a.dupe([]const u8, &.{ adapter.path, "-I", "-m", "debugpy.adapter" }),
            .dotnet => try a.dupe([]const u8, &.{ adapter.path, "--interpreter=vscode" }),
            .delve => try a.dupe([]const u8, &.{ adapter.path, "dap", "--listen", try std.fmt.allocPrint(a, "127.0.0.1:{d}", .{port.?}) }),
            .node, .browser => try a.dupe([]const u8, &.{ adapter.path, uri.localPath(adapter_script.?.path).?, try std.fmt.allocPrint(a, "{d}", .{port.?}), "127.0.0.1" }),
        };
        return .{
            .adapter = adapter,
            .adapter_profile = self.adapter,
            .target = target,
            .runtime_exe = runtime_exe,
            .argv = argv,
            .root = root,
            .cwd = cwd,
            .cwd_identity = cwd_identity,
            .args = self.args,
            .stop_on_entry = self.stop_on_entry,
            .source = source,
            .env = env,
            .granularity = self.granularity,
            .port = port,
            .adapter_script = adapter_script,
            .inspector_port = self.inspector_port,
            .page_url = self.page_url,
        };
    }

    /// Keep the selected js-debug entry unchanged until the adapter session has ended.
    pub fn pinAdapterScript(self: *const Preparation, plan: Plan) !?paths.Pin {
        const script = plan.adapter_script orelse return null;
        var pin = try paths.Pin.init(self.gpa, script.path, false, null);
        errdefer pin.deinit(self.gpa);
        const actual = try paths.canonical(self.gpa, pin.handle());
        defer self.gpa.free(actual);
        const digest = try launch.fingerprint(self.io, paths.asFile(pin.handle()));
        if (!std.mem.eql(u8, actual, script.path) or !std.mem.eql(u8, &digest, &script.sha256))
            return error.ExecutableChanged;
        return pin;
    }

    fn inspectTarget(self: *Preparation, a: std.mem.Allocator, path: []const u8) !launch.Candidate {
        var pin = try paths.Pin.init(a, path, false, null);
        defer pin.deinit(a);
        const file = paths.asFile(pin.handle());
        return .{ .path = try paths.canonical(a, pin.handle()), .sha256 = try launch.fingerprint(self.io, file) };
    }

    fn pinAttachImage(self: *const Preparation, a: std.mem.Allocator, path: []const u8, root: Dir) !paths.Pin {
        return if (self.target.len != 0) pinWorkspacePath(a, path, root, false) else paths.Pin.init(a, path, false, null);
    }

    pub fn pinTarget(self: *const Preparation, plan: Plan, root_pin: Dir) !TargetPin {
        if ((self.adapter.native() or self.adapter == .browser) and self.attach == null)
            return .{ .file = try launch.verified(self.gpa, self.io, plan.target.path, plan.target.sha256) };
        var pin = (if (self.attach != null)
            self.pinAttachImage(self.gpa, plan.target.path, root_pin)
        else
            paths.Pin.init(self.gpa, plan.target.path, false, null)) catch return error.DebugTargetChanged;
        errdefer pin.deinit(self.gpa);
        const actual = try paths.canonical(self.gpa, pin.handle());
        defer self.gpa.free(actual);
        if (!std.mem.eql(u8, plan.target.path, actual)) return error.DebugTargetChanged;
        const digest = try launch.fingerprint(self.io, paths.asFile(pin.handle()));
        if (!std.mem.eql(u8, &digest, &plan.target.sha256)) return error.DebugTargetChanged;
        return .{ .path = pin };
    }

    pub fn pinCwd(self: *const Preparation, root: Dir, plan: Plan) !?paths.Pin {
        const expected = plan.cwd_identity orelse return null;
        var pin = try pinWorkspacePath(self.gpa, plan.cwd, root, true);
        errdefer pin.deinit(self.gpa);
        if ((try paths.identity(pin.handle())) != expected) return error.DebugTargetChanged;
        return pin;
    }
};

pub const TargetPin = union(enum) {
    file: Io.File,
    path: paths.Pin,

    pub fn close(self: *TargetPin, p: *const Preparation) void {
        switch (self.*) {
            .file => |file| file.close(p.io),
            .path => |*pin| pin.deinit(p.gpa),
        }
    }
};

pub fn sendLaunch(plan: *const Plan, a: std.mem.Allocator, writer: *Io.Writer, io: Io, log: *Trace) !void {
    const program = uri.localPath(plan.target.path) orelse return error.InvalidInput;
    const args: ?[]const []const u8 = if (plan.args.len == 0) null else plan.args;
    switch (plan.adapter_profile) {
        .llvm, .codelldb => try wire.send(a, writer, 2, "launch", .{
            .program = program,
            .cwd = plan.cwd,
            .args = args,
            .console = "internalConsole",
            .stopOnEntry = plan.stop_on_entry,
            .disableASLR = false,
            .disableSTDIO = false,
            .shellExpandArguments = false,
            .detachOnError = false,
            .initCommands = .{"settings set target.load-script-from-symbol-file false"},
        }, io, log),
        .python => try wire.send(a, writer, 2, "launch", .{
            .program = program,
            .cwd = plan.cwd,
            .args = args,
            .stopOnEntry = plan.stop_on_entry,
            .python = .{plan.adapter.path},
            .console = "internalConsole",
            .redirectOutput = true,
            .subProcess = false,
            .justMyCode = true,
        }, io, log),
        .dotnet => {
            const managed_args = try std.mem.concat(a, []const u8, &.{ &.{program}, plan.args });
            defer a.free(managed_args);
            try wire.send(a, writer, 2, "launch", .{
                .program = plan.runtime_exe.?.path,
                .args = managed_args,
                .cwd = plan.cwd,
                .stopAtEntry = plan.stop_on_entry,
                .justMyCode = true,
            }, io, log);
        },
        .delve => try wire.send(a, writer, 2, "launch", .{
            .program = program,
            .cwd = plan.cwd,
            .args = args,
            .mode = "exec",
            .stopOnEntry = plan.stop_on_entry,
        }, io, log),
        .node => try wire.send(a, writer, 2, "launch", .{
            .type = "pwa-node",
            .request = "launch",
            .program = program,
            .cwd = plan.cwd,
            .args = args,
            .runtimeExecutable = uri.localPath(plan.adapter.path).?,
            .console = "internalConsole",
            .stopOnEntry = plan.stop_on_entry,
            .autoAttachChildProcesses = false,
            .sourceMaps = true,
            .pauseForSourceMap = true,
            .__workspaceFolder = plan.root,
            .resolveSourceMapLocations = &local_maps,
        }, io, log),
        .browser => try wire.send(a, writer, 2, "launch", .{
            .type = plan.adapter_profile.id(),
            .request = "launch",
            .runtimeExecutable = program,
            .url = plan.page_url orelse return error.InvalidInput,
            .webRoot = plan.root,
            .__workspaceFolder = plan.root,
            .sourceMaps = true,
            .pauseForSourceMap = true,
            .resolveSourceMapLocations = &browser_maps,
            .userDataDir = true,
            .port = 0, // js-debug uses a private pipe, not a TCP debugging listener.
            .cleanUp = "wholeBrowser",
        }, io, log),
    }
}

pub fn sendAttach(plan: *const Plan, pid: u32, a: std.mem.Allocator, writer: *Io.Writer, io: Io, log: *Trace) !void {
    switch (plan.adapter_profile) {
        .llvm, .codelldb => try wire.send(a, writer, 2, "attach", .{
            .pid = pid,
            .program = uri.localPath(plan.target.path) orelse return error.InvalidInput,
            .waitFor = false,
            .stopOnEntry = false,
            .initCommands = .{"settings set target.load-script-from-symbol-file false"},
        }, io, log),
        .python => try wire.send(a, writer, 2, "attach", .{
            .processId = pid,
            .subProcess = false,
            .justMyCode = true,
        }, io, log),
        .dotnet => try wire.send(a, writer, 2, "attach", .{ .processId = pid }, io, log),
        .delve => try wire.send(a, writer, 2, "attach", .{
            .mode = "local",
            .processId = pid,
            .stopOnEntry = false,
        }, io, log),
        .node, .browser => {
            const port = plan.inspector_port orelse return error.InvalidInput;
            try tcp.checkListener(a, port, pid);
            try wire.send(a, writer, 2, "attach", .{
                .type = plan.adapter_profile.id(),
                .request = "attach",
                .address = "127.0.0.1",
                .port = port,
                .runtimeExecutable = uri.localPath(plan.adapter.path).?,
                .cwd = plan.cwd,
                .autoAttachChildProcesses = false,
                .attachExistingChildren = false,
                .sourceMaps = true,
                .pauseForSourceMap = true,
                .__workspaceFolder = plan.root,
                .webRoot = if (plan.page_url != null) plan.root else @as(?[]const u8, null),
                .url = plan.page_url,
                .resolveSourceMapLocations = if (plan.page_url != null)
                    @as([]const []const u8, &browser_maps)
                else
                    &local_maps,
                .restart = false,
            }, io, log);
        },
    }
}

// js-debug resolves these globs relative to the workspace it was given.
const local_maps = [_][]const u8{ "${workspaceFolder}/**", "!**/node_modules/**" };
const browser_maps = local_maps ++ .{ "http://127.0.0.1:*/**", "http://localhost:*/**" };

fn pinWorkspacePath(a: std.mem.Allocator, path: []const u8, root: Dir, directory: bool) !paths.Pin {
    const anchor = try paths.canonical(a, root.handle);
    defer a.free(anchor);
    return processes.pinWithin(a, anchor, try paths.identity(root.handle), path, directory);
}

fn localJoin(a: std.mem.Allocator, root: []const u8, relative: []const u8) ![]const u8 {
    const path = try Dir.path.join(a, &.{ root, relative });
    std.mem.replaceScalar(u8, path, '/', '\\');
    return path;
}
