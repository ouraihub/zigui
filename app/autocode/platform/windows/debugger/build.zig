//! Build and task runner. The host revalidates workspace trust before execution.
const std = @import("std");
const proc = @import("zigui_proc");
const base = @import("zigui_base");
const contract = @import("autocode_debugger_trace");
const launch = @import("../../../lsp/launch.zig");
const uri = @import("../../../lsp/uri.zig");
const tcp = @import("tcp.zig");

const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;

/// This is the complete set of built-in prelaunch commands.
pub const Kind = contract.session.Build;
pub const max_error = 192;
const build_deadline_ms: u64 = 15 * 60 * 1000;
const poll_ms: u64 = 50;
const server_deadline_ms = 30_000;

pub const Status = enum { checking, ready, running, serving, succeeded, failed, canceled, missing, changed };

pub const Snapshot = struct {
    status: Status = .checking,
    inspection: contract.inspection.Snapshot = .{},
    exit_code: ?u32 = null,
    deadline: u64 = 0,
    failure: ?anyerror = null,
    error_text: [max_error]u8 = undefined,
    error_len: usize = 0,

    pub fn errorMessage(self: *const Snapshot) []const u8 {
        return self.error_text[0..self.error_len];
    }
};

pub const Options = struct {
    gpa: Allocator,
    io: Io,
    env: *const Map,
    config: Dir,
    exe: Dir,
    /// Canonical trusted root and its identity, captured by the host.
    root: []const u8,
    root_inode: Io.File.INode,
    kind: Kind,
    task: ?contract.session.Task = null,
    server_port: ?u16 = null,
    waker: ?base.Waker = null,
};

pub const Run = struct {
    output_wake: u64 = 0,
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    io: Io,
    config: Dir,
    exe: Dir,
    root: []const u8,
    root_inode: Io.File.INode,
    kind: Kind,
    command: []const u8,
    args: []const []const u8,
    cwd: []const u8,
    env: Map,
    waker: ?base.Waker,
    server_port: ?u16,
    thread: std.Thread = undefined,
    canceled: std.atomic.Value(bool) = .init(false),
    started: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    mutex: Io.Mutex = .init,
    result: Snapshot = .{},
    candidate: ?launch.Candidate = null,

    /// Prepares the executable without starting it.
    pub fn start(options: Options) !*Run {
        if (options.kind == .none and options.task == null) return error.InvalidInput;
        const self = try options.gpa.create(Run);
        errdefer options.gpa.destroy(self);
        self.* = .{
            .gpa = options.gpa,
            .arena = .init(options.gpa),
            .io = options.io,
            .config = options.config,
            .exe = options.exe,
            .root = undefined,
            .root_inode = options.root_inode,
            .kind = options.kind,
            .command = undefined,
            .args = undefined,
            .cwd = undefined,
            .env = undefined,
            .waker = options.waker,
            .server_port = options.server_port,
        };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        self.root = try a.dupe(u8, options.root);
        if (options.task) |task| {
            self.command = try a.dupe(u8, task.command);
            const args = try a.alloc([]const u8, task.args.len);
            for (task.args, args) |arg, *dest| dest.* = try a.dupe(u8, arg);
            self.args = args;
            const cwd = task.cwd orelse ".";
            self.cwd = if (std.mem.eql(u8, cwd, ".")) self.root else try Dir.path.join(a, &.{ uri.localPath(self.root) orelse return error.InvalidInput, cwd });
            if (!std.mem.eql(u8, cwd, ".")) std.mem.replaceScalar(u8, @constCast(self.cwd), '/', '\\');
        } else {
            self.command = if (self.kind == .zig) "zig" else "cargo";
            self.args = &.{"build"};
            self.cwd = self.root;
        }
        self.env = try launch.environment(options.gpa, options.env);
        errdefer self.env.deinit();
        self.thread = try std.Thread.spawn(.{}, work, .{self});
        return self;
    }

    /// Continues after the host has revalidated the explicit run request.
    pub fn begin(self: *Run) void {
        self.mutex.lockUncancelable(self.io);
        if (self.result.status == .ready and !self.canceled.load(.acquire)) {
            self.result.status = .running;
            self.result.deadline = GetTickCount64() + if (self.server_port != null) @as(u64, server_deadline_ms) else build_deadline_ms;
            self.started.store(true, .release);
            if (self.waker) |waker| waker.wake();
        }
        self.mutex.unlock(self.io);
    }

    pub fn cancel(self: *Run) void {
        self.canceled.store(true, .release);
    }

    pub fn isDone(self: *const Run) bool {
        return self.done.load(.acquire);
    }

    pub fn snapshot(self: *Run) Snapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.result;
    }

    pub fn deinit(self: *Run) void {
        self.cancel();
        self.thread.join();
        self.env.deinit();
        self.arena.deinit();
        self.gpa.destroy(self);
    }

    fn work(self: *Run) void {
        if (self.prepare()) |_| self.waitAndBuild() else |err| self.setFailure(err);
        self.done.store(true, .release);
        if (self.waker) |waker| waker.wake();
    }

    fn prepare(self: *Run) !void {
        if (self.canceled.load(.acquire)) return error.Canceled;
        var root_pin = try pinRoot(self.io, self.root, self.root_inode);
        defer root_pin.close(self.io);
        var cwd_pin = try self.pinCwd();
        defer if (cwd_pin) |*pin| pin.deinit(self.gpa);
        const candidate = try launch.resolve(self.arena.allocator(), self.io, &self.env, self.config, self.exe, self.command);
        if (uri.within(self.root, candidate.path)) return error.InvalidExecutable;
        self.candidate = candidate;
        self.mutex.lockUncancelable(self.io);
        self.result.status = .ready;
        self.mutex.unlock(self.io);
        if (self.waker) |waker| waker.wake();
    }

    fn waitAndBuild(self: *Run) void {
        while (!self.started.load(.acquire)) {
            if (self.canceled.load(.acquire)) return self.setCanceled();
            self.io.sleep(.fromMilliseconds(poll_ms), .awake) catch |err| return self.setFailure(err);
        }
        const code = self.execute() catch |err| return self.setFailure(err);
        self.mutex.lockUncancelable(self.io);
        self.result.exit_code = code;
        self.result.status = if (code == 0 and self.server_port == null) .succeeded else .failed;
        self.result.deadline = 0;
        self.mutex.unlock(self.io);
    }

    fn execute(self: *Run) !u32 {
        var root_pin = try pinRoot(self.io, self.root, self.root_inode);
        defer root_pin.close(self.io);
        var cwd_pin = try self.pinCwd();
        defer if (cwd_pin) |*pin| pin.deinit(self.gpa);
        const candidate = self.candidate orelse return error.InvalidInput;
        // Exact reviewed path and digest are checked immediately before spawn.
        var tool_pin = try launch.verified(self.gpa, self.io, candidate.path, candidate.sha256);
        defer tool_pin.close(self.io);
        if (self.canceled.load(.acquire)) return error.Canceled;
        var argv: [129][]const u8 = undefined;
        if (self.args.len >= argv.len) return error.InvalidInput;
        argv[0] = candidate.path;
        @memcpy(argv[1..][0..self.args.len], self.args);
        if (self.server_port) |port| _ = try tcp.serviceListening(self.gpa, port, null);
        var child = try proc.Child.spawn(self.gpa, .{ .argv = argv[0 .. self.args.len + 1], .env = &self.env, .cwd = self.cwd });
        defer child.deinit();
        child.closeStdin();
        const stdout = try std.Thread.spawn(.{}, readOutput, .{ self, child.stdoutFile() });
        defer {
            child.terminate();
            stdout.join();
        }
        const stderr = try std.Thread.spawn(.{}, readOutput, .{ self, child.stderrFile() });
        defer {
            child.terminate();
            stderr.join();
        }
        const deadline = self.snapshot().deadline;
        var listening = false;
        while (!self.canceled.load(.acquire)) {
            if (self.server_port) |port| {
                const ready = try tcp.serviceListening(self.gpa, port, &child);
                if (ready and !listening) {
                    listening = true;
                    self.mutex.lockUncancelable(self.io);
                    self.result.status = .serving;
                    self.result.deadline = 0;
                    self.mutex.unlock(self.io);
                    if (self.waker) |waker| waker.wake();
                }
                if (!listening and GetTickCount64() >= deadline) return error.ServerTimedOut;
            } else if (GetTickCount64() >= deadline) return error.BuildTimedOut;
            if (try child.waitTimeout(poll_ms)) |code| return code;
        }
        child.terminate();
        _ = child.waitTimeout(poll_ms) catch null;
        return error.Canceled;
    }

    fn pinCwd(self: *Run) !?@import("../embedded_build_files.zig").Pin {
        if (std.mem.eql(u8, self.root, self.cwd)) return null;
        const paths = @import("../embedded_build_files.zig");
        return try paths.Pin.init(self.gpa, self.cwd, true, null);
    }

    fn setCanceled(self: *Run) void {
        self.mutex.lockUncancelable(self.io);
        self.result.status = .canceled;
        self.result.deadline = 0;
        self.mutex.unlock(self.io);
    }

    fn setFailure(self: *Run, err: anyerror) void {
        self.mutex.lockUncancelable(self.io);
        self.result.status = if (self.canceled.load(.acquire)) .canceled else switch (err) {
            error.FileNotFound, error.InvalidExecutable => .missing,
            error.WorkspaceChanged, error.ExecutableChanged => .changed,
            else => .failed,
        };
        self.result.failure = err;
        const name = @errorName(err);
        self.result.error_len = @min(name.len, self.result.error_text.len);
        @memcpy(self.result.error_text[0..self.result.error_len], name[0..self.result.error_len]);
        self.result.deadline = 0;
        self.mutex.unlock(self.io);
    }

    fn readOutput(self: *Run, file: Io.File) void {
        var buffer: [4096]u8 = undefined;
        while (true) {
            const count = file.readStreaming(self.io, &.{&buffer}) catch return;
            if (count == 0) return;
            self.mutex.lockUncancelable(self.io);
            self.result.inspection.output(buffer[0..count]);
            const now = GetTickCount64();
            const wake = now >= self.output_wake;
            if (wake) self.output_wake = now + 80;
            self.mutex.unlock(self.io);
            if (wake) if (self.waker) |waker| waker.wake();
        }
    }
};

fn pinRoot(io: Io, root: []const u8, inode: Io.File.INode) !Dir {
    const dir = try Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false });
    errdefer dir.close(io);
    const info = try dir.stat(io);
    var storage: [Dir.max_path_bytes]u8 = undefined;
    if (info.kind != .directory or info.inode != inode or
        !std.mem.eql(u8, root, storage[0..try dir.realPath(io, &storage)])) return error.WorkspaceChanged;
    return dir;
}

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
