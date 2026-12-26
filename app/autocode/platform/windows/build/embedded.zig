//! Explicit, reviewed build commands only. Build configurations can run toolchain hooks;
//! approval is not a sandbox, and the host also checks workspace trust.
const std = @import("std");
const lifecycle = @import("autocode_embedded_lifecycle");
const View = @import("autocode_shell").EmbeddedTasks;
const Waker = @import("zigui_base").Waker;
const Child = @import("zigui_proc").Child;
const paths = @import("files.zig");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;
const w = std.os.windows;
const Sha256 = std.crypto.hash.sha2.Sha256;
const poll_ms = 25;
const build_ms = 10 * 60 * 1000;
const tail_bytes = 8 * 1024;

pub const Options = struct {
    gpa: Allocator,
    io: Io,
    env: *const Map,
    config: Dir,
    exe: Dir,
    root: []const u8,
    root_inode: Io.File.INode,
    tool: View.Tool,
    executable: []const u8,
    project: []const u8,
    target: []const u8,
    operation: View.Operation,
    waker: ?Waker = null,
};

pub const Run = struct {
    opts: Options,
    arena: std.heap.ArenaAllocator,
    env: Map,
    thread: std.Thread = undefined,
    mutex: Io.Mutex = .init,
    state: View.Snapshot = .{ .phase = .checking },
    output: [3 * (tail_bytes + 32)]u8 = undefined,
    approved: std.atomic.Value(bool) = .init(false),
    canceled: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),

    pub fn start(options: Options) !*Run {
        try validateOperation(options.tool, options.operation, options.target);
        const self = try options.gpa.create(Run);
        errdefer options.gpa.destroy(self);
        self.* = .{ .opts = options, .arena = .init(options.gpa), .env = Map.init(options.gpa) };
        self.state.operation = options.operation;
        errdefer self.arena.deinit();
        errdefer self.env.deinit();
        const a = self.arena.allocator();
        self.opts.root = try a.dupe(u8, options.root);
        self.opts.project = try a.dupe(u8, options.project);
        self.opts.executable = try a.dupe(u8, options.executable);
        self.opts.target = try a.dupe(u8, options.target);
        for ([_][]const u8{ "PATH", "SystemRoot", "WINDIR", "TEMP", "TMP", "USERPROFILE", "LOCALAPPDATA", "APPDATA" }) |key| {
            if (options.env.get(key)) |value| try self.env.put(key, value);
        }
        self.opts.env = &self.env;
        self.thread = try std.Thread.spawn(.{}, work, .{self});
        return self;
    }

    pub fn snapshot(self: *Run, a: Allocator) !View.Snapshot {
        self.mutex.lockUncancelable(self.opts.io);
        defer self.mutex.unlock(self.opts.io);
        var copy = self.state;
        copy.details = try a.dupe(u8, copy.details);
        errdefer a.free(copy.details);
        copy.output = try a.dupe(u8, copy.output);
        return copy; // failure, when present, is a static error name.
    }

    /// Called after the host displays the review and rechecks workspace trust.
    pub fn approve(self: *Run) void {
        self.mutex.lockUncancelable(self.opts.io);
        defer self.mutex.unlock(self.opts.io);
        if (!self.canceled.load(.acquire) and self.transition(.approve)) self.approved.store(true, .release);
    }

    pub fn cancel(self: *Run) void {
        self.canceled.store(true, .release);
    }

    pub fn isDone(self: *const Run) bool {
        return self.done.load(.acquire);
    }

    pub fn deinit(self: *Run) void {
        self.cancel();
        self.thread.join();
        self.env.deinit();
        self.arena.deinit();
        self.opts.gpa.destroy(self);
    }

    fn wake(self: *Run) void {
        if (self.opts.waker) |waker| waker.wake();
    }

    fn work(self: *Run) void {
        const result = self.execute();
        self.mutex.lockUncancelable(self.opts.io);
        self.complete(result);
        self.mutex.unlock(self.opts.io);
        self.done.store(true, .release);
        self.wake();
    }

    fn complete(self: *Run, result: anyerror!u32) void {
        self.state.exit_code = lifecycle.finish(&self.state.phase, result, self.opts.tool, self.opts.operation, &self.state.failure);
        if (self.canceled.load(.acquire)) {
            _ = self.transition(.canceled);
            self.state.failure = "";
        }
    }

    fn transition(self: *Run, event: lifecycle.Event) bool {
        var context: lifecycle.Context = .{};
        var machine = lifecycle.Machine.initExternal(&lifecycle.definition, &context, &self.state.phase) catch unreachable;
        return (machine.tryFire(event) catch unreachable) == .ok;
    }

    fn checkCanceled(self: *Run) !void {
        if (self.canceled.load(.acquire)) return error.Canceled;
    }

    fn execute(self: *Run) !u32 {
        const o = self.opts;
        const a = self.arena.allocator();
        try self.checkCanceled();
        try validateProject(o.tool, o.project);
        try validateTarget(o.target);
        if (!paths.absolute(o.root)) return error.WorkspaceChanged;
        const root = if (o.root.len == 3) o.root else std.mem.trimEnd(u8, o.root, paths.separators);
        const project = try Dir.path.join(a, &.{ root, o.project });
        std.mem.replaceScalar(u8, project, '/', '\\');
        const cwd = Dir.path.dirname(project) orelse return error.InvalidProject;
        const reviewed_project = inspect: {
            var pin = try paths.Pin.init(a, project, false, root.len);
            defer pin.deinit(a);
            break :inspect try self.projectStamp(a, pin, root);
        };
        const exe = try resolveTool(a, o, root);
        const reviewed_tool = inspect: {
            var pin = try paths.Pin.init(a, exe, false, null);
            defer pin.deinit(a);
            try paths.singleLink(pin.handle());
            break :inspect try self.stamp(pin.handle(), 256 * 1024 * 1024);
        };
        var temp: ?paths.Temp = if (o.tool == .keil) try paths.Temp.init(a, o.io, root) else null;
        defer if (temp) |*dir| dir.deinit(a, o.io);
        const args = command(o.tool, o.operation, exe, project, o.target, if (temp) |t| t.log else "");
        const argv = args.slice();
        var review: std.Io.Writer.Allocating = .init(a);
        try review.writer.print("Tool: {s}\nTool SHA-256: {s}\nProject: {s}\nProject SHA-256: {s}\nWorking directory: {s}\nArguments:", .{
            exe, &std.fmt.bytesToHex(reviewed_tool.hash, .lower), project, &std.fmt.bytesToHex(reviewed_project.file.hash, .lower), cwd,
        });
        for (argv[1..]) |arg| try review.writer.print("\n  \"{s}\"", .{arg});
        self.mutex.lockUncancelable(o.io);
        self.state.details = review.written();
        _ = self.transition(.review_ready);
        self.mutex.unlock(o.io);
        self.wake();
        while (!self.approved.load(.acquire)) {
            try self.checkCanceled();
            try o.io.sleep(.fromMilliseconds(poll_ms), .awake);
        }

        var child = spawn: {
            try self.checkCanceled();
            // Reverse the preparation order so the project is re-read immediately before spawn.
            var tool_pin = paths.Pin.init(a, exe, false, null) catch return error.ExecutableChanged;
            defer tool_pin.deinit(a);
            try paths.singleLink(tool_pin.handle());
            if (!std.meta.eql(reviewed_tool, try self.stamp(tool_pin.handle(), 256 * 1024 * 1024))) return error.ExecutableChanged;
            var project_pin = paths.Pin.init(a, project, false, root.len) catch return error.ProjectChanged;
            defer project_pin.deinit(a);
            if (!std.meta.eql(reviewed_project, try self.projectStamp(a, project_pin, root))) return error.ProjectChanged;
            try self.checkCanceled();
            break :spawn try Child.spawn(a, .{ .argv = argv, .env = &self.env, .cwd = cwd });
        };
        defer child.deinit();
        child.closeStdin();
        self.mutex.lockUncancelable(o.io);
        _ = self.transition(.begin);
        self.mutex.unlock(o.io);
        self.wake();
        return self.collect(&child, temp);
    }

    fn stamp(self: *Run, handle: w.HANDLE, max: u64) !Stamp {
        const io = self.opts.io;
        const file = paths.asFile(handle);
        const len = try file.length(io);
        if (len > max) return error.FileTooLarge;
        var hash = Sha256.init(.{});
        var bytes: [32 * 1024]u8 = undefined;
        var at: u64 = 0;
        while (at < len) {
            try self.checkCanceled();
            const chunk = bytes[0..@min(bytes.len, len - at)];
            if (try file.readPositionalAll(io, chunk, at) != chunk.len) return error.FileChanged;
            hash.update(chunk);
            at += chunk.len;
        }
        return .{ .id = try paths.identity(handle), .hash = hash.finalResult() };
    }

    fn projectStamp(self: *Run, a: Allocator, pin: paths.Pin, root: []const u8) !ProjectStamp {
        const root_handle = pin.root orelse return error.WorkspaceChanged;
        const root_dir: Dir = .{ .handle = root_handle };
        if ((try root_dir.stat(self.opts.io)).inode != self.opts.root_inode) return error.WorkspaceChanged;
        const canonical_root = try paths.canonical(a, root_handle);
        defer a.free(canonical_root);
        if (!paths.within(root, canonical_root) or !paths.within(canonical_root, root)) return error.WorkspaceChanged;
        return .{ .root = try paths.identity(root_handle), .file = try self.stamp(pin.handle(), 16 * 1024 * 1024) };
    }

    fn collect(self: *Run, child: *Child, temp: ?paths.Temp) !u32 {
        const deadline = GetTickCount64() + build_ms;
        var next_wake: u64 = 0;
        var out: Tail = .{};
        var err: Tail = .{};
        var log: Tail = .{};
        defer self.publishOutput(&out, &err, &log);
        const result: anyerror!u32 = while (true) {
            if (self.canceled.load(.acquire)) break error.Canceled;
            const now = GetTickCount64();
            if (now >= deadline) break if (self.opts.operation == .flash) error.FlashTimedOut else error.BuildTimedOut;
            const stdout_ready = out.poll(child.stdoutFile());
            const stderr_ready = err.poll(child.stderrFile());
            const drained = stdout_ready or stderr_ready;
            if (drained and now >= next_wake) {
                self.publishOutput(&out, &err, &log);
                next_wake = now + 150;
            }
            if (child.waitTimeout(if (drained) 0 else poll_ms) catch |e| break e) |code| break code;
        };
        // No blocking reader threads or watchdog joins. Close the job even if its main process exited.
        child.terminate();
        for (0..16) |_| {
            const stdout_ready = out.poll(child.stdoutFile());
            const stderr_ready = err.poll(child.stderrFile());
            if (!stdout_ready and !stderr_ready) break;
        }
        if (temp) |dir| log.readLog(self.opts.gpa, self.opts.io, dir);
        return result;
    }

    fn publishOutput(self: *Run, out: *const Tail, err: *const Tail, log: *const Tail) void {
        {
            self.mutex.lockUncancelable(self.opts.io);
            defer self.mutex.unlock(self.opts.io);
            var len: usize = 0;
            for ([_]*const Tail{ out, err, log }, [_][]const u8{ "stdout", "stderr", "Keil log" }, [_]u32{ 1, 1, 0 }) |tail, label, codepage| {
                if (tail.len == 0) continue;
                len += (std.fmt.bufPrint(self.output[len..], "{s}{s}:\n", .{ if (len == 0) "" else "\n", label }) catch unreachable).len;
                len += tail.text(self.output[len..][0..tail_bytes], codepage);
            }
            self.state.output = self.output[0..len];
        }
        self.wake();
    }
};

const Stamp = struct { id: u96, hash: [Sha256.digest_length]u8 };
const ProjectStamp = struct { root: u96, file: Stamp };

fn validateProject(tool: View.Tool, project: []const u8) !void {
    var parts = std.mem.splitScalar(u8, project, '/');
    var last: []const u8 = "";
    while (parts.next()) |part| {
        if (!paths.component(part)) return error.InvalidProject;
        last = part;
    }
    const ok = switch (tool) {
        .platformio => std.ascii.eqlIgnoreCase(last, "platformio.ini"),
        .keil => std.ascii.endsWithIgnoreCase(last, ".uvprojx") or std.ascii.endsWithIgnoreCase(last, ".uvproj"),
    };
    if (!ok) return error.InvalidProject;
}

fn validateOperation(tool: View.Tool, operation: View.Operation, target: []const u8) !void {
    if (tool != .keil and operation != .build) return error.UnsupportedOperation;
    if (operation == .flash and std.mem.trim(u8, target, " \t").len == 0) return error.FlashTargetRequired;
}

fn validateTarget(target: []const u8) !void {
    if (target.len == 0) return;
    if (target.len > 1024 or target[0] == '-' or target[0] == '/' or !std.unicode.utf8ValidateSlice(target)) return error.InvalidTarget;
    for (target) |byte| if (byte < 32 or byte == 127 or byte == '"') return error.InvalidTarget;
}

fn resolveTool(a: Allocator, o: Options, root: []const u8) ![]const u8 {
    const config = try paths.canonical(a, o.config.handle);
    const exe_dir = try paths.canonical(a, o.exe.handle);
    var blocked: std.ArrayList([]const u8) = .empty;
    try blocked.append(a, root);
    for ([_][]const u8{ config, config, exe_dir }, [_][]const u8{ "extensions", "agent_engines", "catalog" }) |parent, sub| {
        const path = try Dir.path.join(a, &.{ parent, sub });
        try blocked.append(a, path);
        if (paths.resolve(a, path, true)) |canonical| {
            try blocked.append(a, canonical);
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }
    if (o.executable.len != 0) return inspectTool(a, blocked.items, o.executable);
    if (o.tool != .platformio) return error.ExecutableRequired;
    var entries = std.mem.splitScalar(u8, o.env.get("PATH") orelse return error.ExecutableNotFound, ';');
    while (entries.next()) |entry| {
        const dir = std.mem.trim(u8, entry, " \t\"");
        if (!paths.absolute(dir)) continue;
        for ([_][]const u8{ "pio.exe", "platformio.exe" }) |name| {
            const candidate = try Dir.path.join(a, &.{ dir, name });
            defer a.free(candidate);
            return inspectTool(a, blocked.items, candidate) catch |err| switch (err) {
                error.FileNotFound, error.DisallowedExecutable => continue,
                else => return err,
            };
        }
    }
    return error.ExecutableNotFound;
}

fn inspectTool(a: Allocator, blocked: []const []const u8, path: []const u8) ![]const u8 {
    if (!paths.absolute(path) or !std.ascii.endsWithIgnoreCase(path, ".exe")) return error.InvalidExecutable;
    const normalized = try a.dupe(u8, path);
    defer a.free(normalized);
    std.mem.replaceScalar(u8, normalized, '/', '\\');
    for (blocked) |dir| if (paths.within(dir, normalized)) return error.DisallowedExecutable;
    const canonical = try paths.resolve(a, normalized, false);
    errdefer a.free(canonical);
    if (!std.ascii.endsWithIgnoreCase(canonical, ".exe")) return error.InvalidExecutable;
    for (blocked) |dir| if (paths.within(dir, canonical)) return error.DisallowedExecutable;
    return canonical;
}

const Args = struct {
    items: [9][]const u8 = undefined,
    len: usize = 0,

    fn slice(self: *const Args) []const []const u8 {
        return self.items[0..self.len];
    }

    fn append(self: *Args, items: []const []const u8) void {
        @memcpy(self.items[self.len..][0..items.len], items);
        self.len += items.len;
    }
};
fn command(tool: View.Tool, operation: View.Operation, exe: []const u8, project: []const u8, target: []const u8, log: []const u8) Args {
    var args: Args = .{};
    switch (tool) {
        .platformio => {
            args.append(&.{ exe, "run", "--target", "buildprog", "--disable-auto-clean", "--project-conf", project });
            if (target.len != 0) args.append(&.{ "--environment", target });
        },
        .keil => {
            const flag = switch (operation) {
                .build => "-b",
                .rebuild => "-r",
                .flash => "-f",
            };
            args.append(&.{ exe, flag, project, "-j0" });
            if (target.len != 0) args.append(&.{ "-t", target });
            args.append(&.{ "-o", log });
        },
    }
    return args;
}

fn exitPhase(tool: View.Tool, operation: View.Operation, code: u32) View.Phase {
    return if (code == 0) .succeeded else if (tool == .keil and operation != .flash and code == 1) .warnings else .failed;
}

const Tail = struct {
    bytes: [tail_bytes]u8 = undefined,
    len: usize = 0,
    head: [32]u8 = undefined,
    head_len: usize = 0,
    skipped: u64 = 0,

    fn poll(self: *Tail, file: Io.File) bool {
        var bytes: [4096]u8 = undefined;
        var n: u32 = 0;
        if (!PeekNamedPipe(file.handle, null, 0, null, &n, null).toBool() or n == 0) return false;
        if (!ReadFile(file.handle, &bytes, @min(bytes.len, n), &n, null).toBool() or n == 0) return false;
        const head = @min(self.head.len - self.head_len, n);
        @memcpy(self.head[self.head_len..][0..head], bytes[0..head]);
        self.head_len += head;
        const drop = self.len + n -| self.bytes.len;
        std.mem.copyForwards(u8, self.bytes[0 .. self.len - drop], self.bytes[drop..self.len]);
        self.len -= drop;
        self.skipped += drop;
        @memcpy(self.bytes[self.len..][0..n], bytes[0..n]);
        self.len += n;
        return true;
    }

    fn readLog(self: *Tail, a: Allocator, io: Io, dir: paths.Temp) void {
        const file = dir.openLog(a) catch return;
        defer file.close(io);
        const len = file.length(io) catch return;
        self.head_len = file.readPositionalAll(io, &self.head, 0) catch return;
        self.skipped = len -| self.bytes.len;
        self.len = file.readPositionalAll(io, &self.bytes, self.skipped) catch 0;
    }

    fn text(self: *const Tail, dest: []u8, codepage: u32) usize {
        const head = self.head[0..self.head_len];
        var raw = self.bytes[0..self.len];
        // Prefer BOMs, but µVision can also write UTF-16LE without one.
        const utf16le = std.mem.startsWith(u8, head, "\xff\xfe") or
            (head.len >= 8 and head[1] == 0 and head[3] == 0 and head[5] == 0 and head[7] == 0);
        const utf16be = std.mem.startsWith(u8, head, "\xfe\xff");
        var wide: [tail_bytes]u16 = undefined;
        var converted: [3 * tail_bytes]u8 = undefined;
        if (utf16le or utf16be) {
            if ((self.skipped & 1) != 0) raw = raw[1..];
            const units = wide[0 .. raw.len / 2];
            for (units, 0..) |*unit, i| unit.* = std.mem.readInt(u16, raw[2 * i ..][0..2], if (utf16le) .little else .big);
            raw = converted[0..std.unicode.wtf16LeToWtf8(&converted, units)];
        } else {
            if (self.skipped != 0) {
                var i: usize = 0;
                while (i < @min(raw.len, 3) and raw[i] & 0xc0 == 0x80) : (i += 1) {}
                if (std.unicode.utf8ValidateSlice(raw[i..])) raw = raw[i..];
            }
            if (!std.unicode.utf8ValidateSlice(raw) and raw.len != 0) {
                const n = MultiByteToWideChar(codepage, 0, raw.ptr, @intCast(raw.len), &wide, wide.len);
                if (n > 0) raw = converted[0..std.unicode.wtf16LeToWtf8(&converted, wide[0..@intCast(n)])];
            }
        }
        // Keep the latest decoded text if a legacy code page expanded the byte count.
        var i = raw.len -| dest.len;
        while (i < raw.len and raw[i] & 0xc0 == 0x80) : (i += 1) {}
        var len: usize = 0;
        while (i < raw.len) {
            const width = std.unicode.utf8ByteSequenceLength(raw[i]) catch 0;
            const scalar = if (width == 0 or width > raw.len - i) 0xfffd else std.unicode.utf8Decode(raw[i..][0..width]) catch 0xfffd;
            i += if (scalar == 0xfffd) 1 else width;
            if (scalar == '\r' or scalar == 0xfeff or (scalar >= 127 and scalar <= 159) or
                (scalar < 32 and scalar != '\n' and scalar != '\t')) continue;
            const size = std.unicode.utf8CodepointSequenceLength(scalar) catch unreachable;
            if (size > dest.len - len) break;
            len += std.unicode.utf8Encode(scalar, dest[len..]) catch unreachable;
        }
        return len;
    }
};

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn PeekNamedPipe(w.HANDLE, ?*anyopaque, u32, ?*u32, *u32, ?*u32) callconv(.winapi) w.BOOL;
extern "kernel32" fn ReadFile(w.HANDLE, [*]u8, u32, *u32, ?*anyopaque) callconv(.winapi) w.BOOL;
extern "kernel32" fn MultiByteToWideChar(u32, u32, [*]const u8, i32, [*]u16, i32) callconv(.winapi) i32;

test "embedded build fixes PlatformIO target and Keil switches" {
    const t = std.testing;
    const exe = "C:\\tool box\\builder.exe";
    const ini = "C:\\workspace\\board a\\platformio.ini";
    const proj = "C:\\workspace\\board a\\demo.uvprojx";
    const log = "C:\\Temp\\unique\\build.log";
    for ([_]struct { args: Args, want: []const []const u8 }{
        .{ .args = command(.platformio, .build, exe, ini, "release", ""), .want = &.{ exe, "run", "--target", "buildprog", "--disable-auto-clean", "--project-conf", ini, "--environment", "release" } },
        .{ .args = command(.keil, .rebuild, exe, proj, "Board A", log), .want = &.{ exe, "-r", proj, "-j0", "-t", "Board A", "-o", log } },
        .{ .args = command(.keil, .build, exe, proj, "", log), .want = &.{ exe, "-b", proj, "-j0", "-o", log } },
        .{ .args = command(.keil, .flash, exe, proj, "Board A", log), .want = &.{ exe, "-f", proj, "-j0", "-t", "Board A", "-o", log } },
    }) |case| {
        try t.expectEqual(case.want.len, case.args.len);
        for (case.want, case.args.slice()) |want, actual| try t.expectEqualStrings(want, actual);
    }
    try t.expectError(error.InvalidTarget, validateTarget("-f"));
    try t.expectError(error.FlashTargetRequired, validateOperation(.keil, .flash, " "));
    try t.expectError(error.UnsupportedOperation, validateOperation(.platformio, .flash, "uno"));
}

test "embedded build distinguishes Keil warnings from exit failures" {
    try std.testing.expectEqual(View.Phase.warnings, exitPhase(.keil, .build, 1));
    try std.testing.expectEqual(View.Phase.failed, exitPhase(.keil, .build, 2));
    try std.testing.expectEqual(View.Phase.failed, exitPhase(.platformio, .build, 1));
    try std.testing.expectEqual(View.Phase.succeeded, exitPhase(.keil, .flash, 0));
    try std.testing.expectEqual(View.Phase.failed, exitPhase(.keil, .flash, 1));
}

test "embedded build decodes a Windows log tail after a partial UTF-16 code unit" {
    var tail: Tail = .{ .skipped = tail_bytes - 1, .head_len = 2 };
    @memcpy(tail.head[0..2], "\xff\xfe");
    const bytes = "\x00\xb5\x00\x0d\x00\x0a\x00";
    @memcpy(tail.bytes[0..bytes.len], bytes);
    tail.len = bytes.len;
    var out: [tail_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("µ\n", out[0..tail.text(&out, 0)]);
}
