//! One user-started turn in a Windows process job. Workers own the pipes and deliver
//! events to the UI thread; the job is terminated on stop, timeout and window teardown.
const std = @import("std");
const base = @import("zigui_base");
const proc = @import("zigui_proc");
const events = @import("autocode_agent_events");
const launch = @import("launch.zig");
const wire = @import("wire.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;

pub const Turn = struct {
    gpa: Allocator,
    io: Io,
    waker: base.Waker,
    args: std.heap.ArenaAllocator,
    env: *const Map,
    cwd: []const u8,
    prompt: []const u8,
    backend: events.Backend,
    source: ?@import("managed.zig").Selection = null,
    config: ?Io.Dir = null,
    thread: std.Thread = undefined,

    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    child: ?*proc.Child = null,
    stop_reason: ?events.Outcome = null,
    result: ?Result = null,
    waiting: ?u64 = null,
    decision: ?events.Decision = null,
    permission_id: u64 = 0,
    bytes: usize = 0,
    frames: usize = 0,
    queue: [capacity]events.Event = undefined,
    head: usize = 0,
    count: usize = 0,

    pub const capacity = 128;
    pub const max_prompt_bytes = 128 * 1024;
    const max_event_bytes = 4 * 1024 * 1024;
    const max_events = 65_536;
    const max_turn_ms = 5 * 60 * 1000;
    pub const Result = struct { outcome: events.Outcome, missing: bool = false };
    pub const Batch = struct { len: usize, result: ?Result };

    /// `env` and `waker` must outlive deinit. cwd and prompt are copied before returning.
    pub fn start(gpa: Allocator, io: Io, waker: base.Waker, env: *const Map, backend: events.Backend, cwd: []const u8, prompt: []const u8) !*Turn {
        return startWithSource(gpa, io, waker, env, backend, cwd, prompt, null, null);
    }

    pub fn startWithSource(gpa: Allocator, io: Io, waker: base.Waker, env: *const Map, backend: events.Backend, cwd: []const u8, prompt: []const u8, source: ?@import("managed.zig").Selection, config: ?Io.Dir) !*Turn {
        if (prompt.len == 0 or prompt.len > max_prompt_bytes) return error.InvalidPrompt;
        const self = try gpa.create(Turn);
        errdefer gpa.destroy(self);
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const root = try a.dupe(u8, cwd);
        const message = try a.dupe(u8, prompt);
        self.* = .{ .gpa = gpa, .io = io, .waker = waker, .args = arena, .env = env, .cwd = root, .prompt = message, .backend = backend };
        self.config = config;
        if (source) |selection| self.source = try selection.clone(a);
        self.args = arena;
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    pub fn stop(self: *Turn) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.stopLocked(.canceled);
    }

    pub fn deinit(self: *Turn) void {
        self.stop();
        self.thread.join();
        while (self.count > 0) : (self.count -= 1) {
            release(self.gpa, self.queue[self.head]);
            self.head = (self.head + 1) % capacity;
        }
        self.args.deinit();
        self.gpa.destroy(self);
    }

    pub fn reply(self: *Turn, id: u64, decision: events.Decision) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stop_reason != null or self.waiting != id or self.decision != null) return false;
        self.decision = decision;
        self.changed.broadcast(self.io);
        return true;
    }

    /// Moves all currently queued events to the UI thread, including any preceding the terminal result.
    pub fn take(self: *Turn, out: *[capacity]events.Event) Batch {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const len = self.count;
        for (out[0..len], 0..) |*event, i| event.* = self.queue[(self.head + i) % capacity];
        self.head = (self.head + len) % capacity;
        self.count = 0;
        self.changed.broadcast(self.io);
        return .{ .len = len, .result = self.result };
    }

    pub fn release(gpa: Allocator, event: events.Event) void {
        switch (event) {
            .text_delta, .text_completed => |text| gpa.free(text),
            .tool_started => |item| gpa.free(item.label),
            .permission_requested => |item| gpa.free(item.summary),
            else => {},
        }
    }

    fn stopLocked(self: *Turn, reason: events.Outcome) void {
        if (self.stop_reason != null or self.result != null) return;
        self.stop_reason = reason;
        if (self.child) |child| child.terminate();
        self.changed.broadcast(self.io);
    }

    fn run(self: *Turn) void {
        var result: Result = .{ .outcome = .failed };
        if (self.execute()) |outcome| {
            result.outcome = outcome;
        } else |err| {
            result.missing = err == error.FileNotFound or err == error.RuntimeMissing;
        }
        self.mutex.lockUncancelable(self.io);
        if (self.stop_reason) |reason| result = .{ .outcome = reason };
        self.result = result;
        self.mutex.unlock(self.io);
        self.waker.wake();
    }

    fn execute(self: *Turn) !events.Outcome {
        const a = self.args.allocator();
        const base_args = (try launch.resolve(a, self.io, self.env, self.config, self.backend)).argv;
        var projection = if (self.source) |source| try @import("managed.zig").Launch.init(a, self.io, self.env, self.backend, source) else null;
        defer if (projection) |*value| value.deinit(self.io);
        const args = if (projection) |value| try std.mem.concat(a, []const u8, &.{ base_args, value.args }) else base_args;
        var child = try proc.Child.spawn(self.gpa, .{ .argv = args, .cwd = self.cwd, .env = if (projection != null) &projection.?.env else null });
        defer child.deinit();
        self.mutex.lockUncancelable(self.io);
        if (self.stop_reason != null) {
            self.mutex.unlock(self.io);
            return error.Stopped;
        }
        self.child = &child;
        self.mutex.unlock(self.io);
        var stderr: ?std.Thread = null;
        var timer: ?std.Thread = null;
        defer {
            self.mutex.lockUncancelable(self.io);
            child.terminate();
            self.child = null;
            self.changed.broadcast(self.io);
            self.mutex.unlock(self.io);
            if (stderr) |thread| thread.join();
            if (timer) |thread| thread.join();
            _ = child.waitTimeout(500) catch null;
        }
        stderr = try std.Thread.spawn(.{}, drainStderr, .{ self.io, child.stderrFile() });
        timer = try std.Thread.spawn(.{}, watchdog, .{self});
        const buffer = try self.gpa.alloc(u8, wire.line_limit + 2);
        defer self.gpa.free(buffer);
        var output = child.stdoutFile().readerStreaming(self.io, buffer);
        var input_buffer: [4096]u8 = undefined;
        var input = child.stdinFile().?.writerStreaming(self.io, &input_buffer);
        var reader = try proc.JsonlReader.init(&output.interface, wire.line_limit);
        var tools: wire.Tools = .{};
        defer tools.deinit(self.gpa);
        const link: wire.Link = .{
            .gpa = self.gpa,
            .reader = &reader,
            .writer = &input.interface,
            .sink = .{ .ptr = self, .emit = emit, .permission = permission },
            .tools = &tools,
        };
        return switch (self.backend) {
            .pi => @import("pi.zig").run(link, self.cwd, self.prompt),
            .omp => @import("omp.zig").run(link, self.cwd, self.prompt),
            .dsh => @import("dsh.zig").run(link, self.cwd, self.prompt),
        };
    }

    fn drainStderr(io: Io, file: Io.File) void {
        var buffer: [8192]u8 = undefined;
        while (true) _ = file.readStreaming(io, &.{&buffer}) catch return;
    }

    fn deadline(io: Io, ms: u32) Io.Timeout {
        return .{ .deadline = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(ms) }) };
    }

    fn watchdog(self: *Turn) void {
        const limit = deadline(self.io, max_turn_ms);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.child != null and self.stop_reason == null) {
            self.changed.waitTimeout(self.io, &self.mutex, limit) catch {
                self.stopLocked(.timed_out);
                return;
            };
        }
    }

    fn emit(ptr: *anyopaque, event: events.Event) !void {
        const self: *Turn = @ptrCast(@alignCast(ptr));
        const size = switch (event) {
            .text_delta, .text_completed => |text| text.len,
            .tool_started => |item| item.label.len,
            .permission_requested => |item| item.summary.len,
            else => 0,
        };
        if (size > max_event_bytes - self.bytes or self.frames == max_events) return error.LimitExceeded;
        self.bytes += size;
        self.frames += 1;
        self.mutex.lockUncancelable(self.io);
        errdefer self.mutex.unlock(self.io);
        while (self.count == capacity and self.stop_reason == null) self.changed.waitUncancelable(self.io, &self.mutex);
        if (self.stop_reason != null) return error.Stopped;
        const owned: events.Event = switch (event) {
            .text_delta => |text| .{ .text_delta = try self.gpa.dupe(u8, text) },
            .text_completed => |text| .{ .text_completed = try self.gpa.dupe(u8, text) },
            .tool_started => |item| .{ .tool_started = .{ .id = item.id, .label = try self.gpa.dupe(u8, item.label) } },
            .permission_requested => |item| .{ .permission_requested = .{ .id = item.id, .summary = try self.gpa.dupe(u8, item.summary) } },
            else => event,
        };
        self.queue[(self.head + self.count) % capacity] = owned;
        self.count += 1;
        self.mutex.unlock(self.io);
        self.waker.wake();
    }

    fn permission(ptr: *anyopaque, summary: []const u8, millis: ?u32) !bool {
        const self: *Turn = @ptrCast(@alignCast(ptr));
        const limit = deadline(self.io, @min(millis orelse max_turn_ms, max_turn_ms));
        self.mutex.lockUncancelable(self.io);
        self.permission_id += 1;
        const id = self.permission_id;
        self.waiting = id;
        self.decision = null;
        self.mutex.unlock(self.io);
        try emit(ptr, .{ .permission_requested = .{ .id = id, .summary = summary } });
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        defer self.waiting = null;
        while (self.decision == null and self.stop_reason == null) {
            self.changed.waitTimeout(self.io, &self.mutex, limit) catch {
                self.stopLocked(.timed_out);
                return error.Stopped;
            };
        }
        if (self.stop_reason != null) return error.Stopped;
        return self.decision.? == .allow_once;
    }
};
