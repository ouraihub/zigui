//! Prepares the reviewed executable, target and arguments for a local DAP session.
const std = @import("std");
const base = @import("zigui_base");
const launch = @import("../../lsp/launch.zig");
const uri = @import("../../lsp/uri.zig");
const files = @import("autocode_project").editor_file;
const wire = @import("debugger_protocol.zig");
const Trace = @import("debugger_log.zig").Trace;
const paths = @import("embedded_build_files.zig");
const tcp = @import("debugger_tcp.zig");
const Io = std.Io;
const Dir = Io.Dir;
const w = std.os.windows;
const Runtime = @import("../../lsp/controller.zig").Runtime;
const E = @import("autocode_settings_contract").editor;
const Adapter = @import("autocode_shell").Debugger.Adapter;

pub const Plan = struct {
    adapter: launch.Candidate,
    adapter_profile: Adapter,
    target: launch.Candidate,
    runtime_exe: ?launch.Candidate,
    argv: []const []const u8,
    root: []const u8,
    source: []const u8,
    details: []const u8,
    env: std.process.Environ.Map,
    granularity: E.debugger.SteppingGranularity,
    port: ?u16,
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
        const command = if (self.executable.len == 0) self.adapter.command() else self.executable;
        if (self.executable.len != 0 and !paths.absolute(command)) return error.InvalidInput;
        const adapter = launch.resolve(a, self.io, runtime.env, runtime.config, runtime.exe, command) catch |err|
            return if (err == error.FileNotFound) error.AdapterNotFound else err;
        const target = if (self.adapter.native())
            try launch.resolve(a, self.io, runtime.env, runtime.config, runtime.exe, target_path)
        else
            try self.inspectTarget(a, target_path);
        const runtime_exe = if (self.adapter == .dotnet) try launch.resolve(a, self.io, runtime.env, runtime.config, runtime.exe, "dotnet") else null;
        if (runtime_exe) |host| if (uri.within(self.root, host.path)) return error.InvalidInput;
        if (!uri.within(self.root, target.path) or !w.eqlIgnoreCaseWtf8(target.path, target_path) or
            uri.within(self.root, adapter.path) or !std.unicode.utf8ValidateSlice(adapter.path) or
            !std.unicode.utf8ValidateSlice(target.path)) return error.InvalidInput;
        var env = std.process.Environ.Map.init(a);
        for ([_][]const u8{ "SystemRoot", "WINDIR", "TEMP", "TMP" }) |name| {
            if (runtime.env.get(name)) |value| try env.put(name, value);
        }
        // Older Windows LLDB releases open a console even for internalConsole.
        // Keep it from stealing focus while the adapter owns the debuggee.
        if (self.adapter.native()) try env.put("LLDB_LAUNCH_INFERIORS_WITHOUT_CONSOLE", "true");
        const port = if (self.adapter == .llvm and self.tcp_timeout != null) blk: {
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
        };
        const args = try std.mem.join(a, " ", argv[1..]);
        const host_details = if (runtime_exe) |host| try a.print("\nRuntime: {s}\nSHA-256: {s}\n", .{ host.path, std.fmt.bytesToHex(host.sha256, .lower) }) else "";
        const details = try a.print("Adapter: {s}\nArguments: {s}\nSHA-256: {s}\n{s}\nTarget: {s}\nSHA-256: {s}\n\nWorking directory: {s}\nBreakpoint: {s}:{d}", .{
            adapter.path, args, std.fmt.bytesToHex(adapter.sha256, .lower), host_details, target.path,
            std.fmt.bytesToHex(target.sha256, .lower), root, source, self.line,
        });
        return .{ .adapter = adapter, .adapter_profile = self.adapter, .target = target, .runtime_exe = runtime_exe, .argv = argv, .root = root, .source = source, .details = details, .env = env, .granularity = self.granularity, .port = port };
    }

    fn inspectTarget(self: *Preparation, a: std.mem.Allocator, path: []const u8) !launch.Candidate {
        var pin = try paths.Pin.init(a, path, false, null);
        defer pin.deinit(a);
        const file = paths.asFile(pin.handle());
        return .{ .path = try paths.canonical(a, pin.handle()), .sha256 = try launch.fingerprint(self.io, file) };
    }

    pub fn pinTarget(self: *const Preparation, plan: Plan) !TargetPin {
        if (self.adapter.native()) return .{ .file = try launch.verified(self.gpa, self.io, plan.target.path, plan.target.sha256) };
        var pin = paths.Pin.init(self.gpa, plan.target.path, false, null) catch return error.DebugTargetChanged;
        errdefer pin.deinit(self.gpa);
        const digest = try launch.fingerprint(self.io, paths.asFile(pin.handle()));
        if (!std.mem.eql(u8, &digest, &plan.target.sha256)) return error.DebugTargetChanged;
        return .{ .path = pin };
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
    switch (plan.adapter_profile) {
        .llvm, .codelldb => try wire.send(a, writer, 2, "launch", .{
            .program = program,
            .cwd = plan.root,
            .console = "internalConsole",
            .stopOnEntry = false,
            .disableASLR = false,
            .disableSTDIO = false,
            .shellExpandArguments = false,
            .detachOnError = false,
            .initCommands = .{"settings set target.load-script-from-symbol-file false"},
        }, io, log),
        .python => try wire.send(a, writer, 2, "launch", .{
            .program = program,
            .cwd = plan.root,
            .python = .{plan.adapter.path},
            .console = "internalConsole",
            .redirectOutput = true,
            .subProcess = false,
            .justMyCode = true,
        }, io, log),
        .dotnet => try wire.send(a, writer, 2, "launch", .{
            .program = plan.runtime_exe.?.path,
            .args = .{program},
            .cwd = plan.root,
            .stopAtEntry = false,
            .justMyCode = true,
        }, io, log),
    }
}

fn localJoin(a: std.mem.Allocator, root: []const u8, relative: []const u8) ![]const u8 {
    const path = try Dir.path.join(a, &.{ root, relative });
    std.mem.replaceScalar(u8, path, '/', '\\');
    return path;
}
