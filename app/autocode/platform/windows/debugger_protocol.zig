//! DAP framing and single-session state. The Node profile handles its root handshake separately.
const std = @import("std");
const proc = @import("zigui_proc");
const Trace = @import("debugger_log.zig").Trace;
const Value = std.json.Value;

pub const max_body = 1024 * 1024;
pub const first_resume = 5;

pub fn send(gpa: std.mem.Allocator, out: *std.Io.Writer, seq: u32, command: []const u8, arguments: anytype, io: std.Io, log: ?*Trace) !void {
    const body = try std.json.Stringify.valueAlloc(gpa, .{
        .type = "request",
        .seq = seq,
        .command = command,
        .arguments = arguments,
    }, .{ .emit_null_optional_fields = false });
    defer gpa.free(body);
    try proc.writeStdio(out, body);
    try out.flush();
    if (log) |trace| trace.sent(io, command, seq, body.len);
}

pub fn initialize(gpa: std.mem.Allocator, out: *std.Io.Writer, io: std.Io, log: ?*Trace, adapter_id: []const u8, child_sessions: bool) !void {
    try send(gpa, out, 1, "initialize", .{
        .clientID = "autocode",
        .adapterID = adapter_id,
        .linesStartAt1 = true,
        .columnsStartAt1 = true,
        .pathFormat = "path",
        .supportsRunInTerminalRequest = false,
        .supportsStartDebuggingRequest = child_sessions,
        .@"$__lldb_sourceInitFile" = false,
    }, io, log);
}

/// Acknowledge the one validated js-debug child request on the root connection.
pub fn acceptChild(gpa: std.mem.Allocator, out: *std.Io.Writer, request: u32) !void {
    const body = try std.json.Stringify.valueAlloc(gpa, .{
        .type = "response",
        .seq = first_resume,
        .request_seq = request,
        .command = "startDebugging",
        .success = true,
    }, .{});
    defer gpa.free(body);
    try proc.writeStdio(out, body);
    try out.flush();
}

pub const Mode = enum { launch, attach };

pub fn disconnect(gpa: std.mem.Allocator, out: *std.Io.Writer, seq: u32, mode: Mode, io: std.Io, log: ?*Trace) !void {
    try send(gpa, out, seq, "disconnect", .{ .terminateDebuggee = mode == .launch }, io, log);
}

// Windows anonymous pipes support PIPE_NOWAIT on the write handle. Do not let
// an unresponsive adapter block detach while its input buffer is full.
pub const AttachPipe = struct {
    const Io = std.Io;
    const w = std.os.windows;
    const io_ms = 600;

    reader: Io.Reader,
    writer: Io.Writer,
    rx: Io.File,
    tx: w.HANDLE,
    io: Io,
    read_deadline: u64 = 0,

    pub fn init(io: Io, rx: Io.File, tx: Io.File, rx_buffer: []u8, tx_buffer: []u8) !AttachPipe {
        const nowait: u32 = 1; // PIPE_NOWAIT, byte mode
        if (!SetNamedPipeHandleState(tx.handle, &nowait, null, null).toBool()) return error.AttachUnsupported;
        return .{
            .reader = .{ .vtable = &.{ .stream = stream }, .buffer = rx_buffer, .seek = 0, .end = 0 },
            .writer = .{ .vtable = &.{ .drain = drain }, .buffer = tx_buffer },
            .rx = rx,
            .tx = tx.handle,
            .io = io,
        };
    }

    pub fn beginFrame(self: *AttachPipe) void {
        self.read_deadline = GetTickCount64() + io_ms;
    }

    fn stream(reader: *Io.Reader, writer: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *AttachPipe = @fieldParentPtr("reader", reader);
        if (limit == .nothing) return 0;
        const dest = limit.slice(try writer.writableSliceGreedy(1));
        while (GetTickCount64() < self.read_deadline) {
            const bytes = pipeAvailable(self.rx) orelse return error.EndOfStream;
            if (bytes != 0) {
                const n = self.rx.readStreaming(self.io, &.{dest[0..@min(bytes, dest.len)]}) catch return error.ReadFailed;
                if (n == 0) return error.EndOfStream;
                writer.advance(n);
                return n;
            }
            self.io.sleep(.fromMilliseconds(10), .awake) catch return error.ReadFailed;
        }
        return error.ReadFailed;
    }

    fn drain(writer: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *AttachPipe = @fieldParentPtr("writer", writer);
        if (writer.end != 0) return writer.consume(try self.sendBytes(writer.buffered()));
        for (data, 0..) |bytes, i| {
            if (bytes.len != 0 and (i + 1 != data.len or splat != 0)) return self.sendBytes(bytes);
        }
        return 0;
    }

    fn sendBytes(self: *AttachPipe, bytes: []const u8) Io.Writer.Error!usize {
        const deadline = GetTickCount64() + io_ms;
        while (GetTickCount64() < deadline) {
            var count: u32 = 0;
            if (!WriteFile(self.tx, bytes.ptr, @intCast(bytes.len), &count, null).toBool()) return error.WriteFailed;
            if (count != 0) return count;
            self.io.sleep(.fromMilliseconds(10), .awake) catch return error.WriteFailed;
        }
        return error.WriteFailed;
    }

    extern "kernel32" fn SetNamedPipeHandleState(w.HANDLE, *const u32, ?*u32, ?*u32) callconv(.winapi) w.BOOL;
    extern "kernel32" fn WriteFile(w.HANDLE, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) w.BOOL;
};

pub fn pipeAvailable(file: std.Io.File) ?u32 {
    var bytes: u32 = 0;
    return if (PeekNamedPipe(file.handle, null, 0, null, &bytes, null).toBool()) bytes else null;
}

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn PeekNamedPipe(std.os.windows.HANDLE, ?*anyopaque, u32, ?*u32, *u32, ?*u32) callconv(.winapi) std.os.windows.BOOL;

pub const PendingPause = struct {
    id: u32,

    pub fn sendRequest(self: PendingPause, gpa: std.mem.Allocator, out: *std.Io.Writer, io: std.Io, log: ?*Trace, thread: u32) !void {
        try send(gpa, out, self.id, "pause", .{ .threadId = thread }, io, log);
    }

    pub fn accept(self: PendingPause, message: Message) !bool {
        if (message != .response or message.response.id != self.id) return false;
        if (!message.response.ok or !std.mem.eql(u8, message.response.command, "pause")) return error.PauseFailed;
        return true;
    }
};

pub const Resume = enum {
    continue_target,
    next,
    step_in,
    step_out,

    fn command(self: Resume) []const u8 {
        return switch (self) {
            .continue_target => "continue",
            .next => "next",
            .step_in => "stepIn",
            .step_out => "stepOut",
        };
    }
};

pub const PendingResume = struct {
    id: u32,
    action: Resume,

    pub fn sendRequest(self: PendingResume, gpa: std.mem.Allocator, out: *std.Io.Writer, io: std.Io, log: ?*Trace, thread: u32, granularity: ?[]const u8) !void {
        const command = self.action.command();
        if (self.action != .continue_target and granularity != null) {
            try send(gpa, out, self.id, command, .{ .threadId = thread, .granularity = granularity.? }, io, log);
        } else {
            try send(gpa, out, self.id, command, .{ .threadId = thread }, io, log);
        }
    }

    pub fn accept(self: PendingResume, message: Message) !bool {
        if (message != .response or message.response.id != self.id) return false;
        if (!message.response.ok or !std.mem.eql(u8, message.response.command, self.action.command())) return error.ResumeFailed;
        return true;
    }
};

pub const PendingThreads = struct {
    id: u32,

    pub fn sendRequest(self: PendingThreads, gpa: std.mem.Allocator, out: *std.Io.Writer, io: std.Io, log: ?*Trace) !void {
        try send(gpa, out, self.id, "threads", struct {}{}, io, log);
    }

    pub fn thread(self: PendingThreads, message: Message) !?u32 {
        if (message != .response or message.response.id != self.id) return null;
        if (!message.response.ok or !std.mem.eql(u8, message.response.command, "threads")) return error.PauseFailed;
        const list = field(message.response.body, "threads");
        if (list != .array) return error.PauseFailed;
        for (list.array.items) |item| if (threadId(field(item, "id"))) |id| return id;
        return error.PauseFailed;
    }
};

pub fn field(object: Value, name: []const u8) Value {
    return if (object == .object) object.object.get(name) orelse .null else .null;
}

pub fn text(value: Value) []const u8 {
    return if (value == .string) value.string else "";
}

fn is(value: Value, expected: []const u8) bool {
    return std.mem.eql(u8, text(value), expected);
}

pub fn positive(value: Value) ?u32 {
    if (value != .integer or value.integer <= 0 or value.integer > std.math.maxInt(i32)) return null;
    return @intCast(value.integer);
}

fn threadId(value: Value) ?u32 {
    if (value == .integer and value.integer == 0) return 0;
    return positive(value);
}

fn yes(value: Value) bool {
    return value == .bool and value.bool;
}

pub const Message = union(enum) {
    ignore,
    initialized,
    stopped: struct { thread: u32, breakpoint: bool },
    ended,
    response: struct { id: u32, command: []const u8, ok: bool, body: Value },
};

pub fn decode(value: Value) !Message {
    const kind = field(value, "type");
    if (is(kind, "event")) {
        const name = field(value, "event");
        if (is(name, "initialized")) return .initialized;
        if (is(name, "terminated") or is(name, "exited")) return .ended;
        if (is(name, "stopped")) {
            const body = field(value, "body");
            return .{ .stopped = .{
                .thread = threadId(field(body, "threadId")) orelse return error.InvalidDapMessage,
                .breakpoint = is(field(body, "reason"), "breakpoint"),
            } };
        }
        return .ignore;
    }
    if (is(kind, "response")) return .{ .response = .{
        .id = positive(field(value, "request_seq")) orelse return error.InvalidDapMessage,
        .command = text(field(value, "command")),
        .ok = yes(field(value, "success")),
        .body = field(value, "body"),
    } };
    // Unsupported reverse requests are terminal, never instructions for the host to execute.
    return error.InvalidDapMessage;
}

pub const Startup = struct {
    initialize_ok: bool = false,
    target_ok: bool = false,
    initialized_event: bool = false,
    breakpoint_ok: bool = false,
    configuration_ok: bool = false,
    supports_stepping_granularity: bool = false,
    allow_pending_breakpoint: bool = false,
    mode: Mode = .launch,
    has_breakpoint: bool = true,

    pub const Next = enum { ignore, launch, attach, breakpoint, configure, ready };

    pub fn accept(self: *Startup, message: Message) !Next {
        switch (message) {
            .initialized => {
                if (!self.initialize_ok or self.initialized_event) return error.InvalidDapMessage;
                self.initialized_event = true;
                return if (self.has_breakpoint) .breakpoint else .configure;
            },
            .response => |reply| {
                switch (reply.id) {
                    1 => {
                        if (self.initialize_ok or !std.mem.eql(u8, reply.command, "initialize")) return error.InvalidDapMessage;
                        if (!reply.ok or !yes(field(reply.body, "supportsConfigurationDoneRequest"))) return error.IncompatibleAdapter;
                        self.initialize_ok = true;
                        self.supports_stepping_granularity = yes(field(reply.body, "supportsSteppingGranularity"));
                        return if (self.mode == .attach) .attach else .launch;
                    },
                    2 => {
                        if (!self.initialize_ok or self.target_ok or !std.mem.eql(u8, reply.command, @tagName(self.mode))) return error.InvalidDapMessage;
                        if (!reply.ok) return self.targetFailure();
                        self.target_ok = true;
                    },
                    3 => {
                        if (!self.has_breakpoint or !self.initialized_event or self.breakpoint_ok or !std.mem.eql(u8, reply.command, "setBreakpoints")) return error.InvalidDapMessage;
                        const list = field(reply.body, "breakpoints");
                        if (!reply.ok or list != .array or list.array.items.len != 1) return error.UnverifiedBreakpoint;
                        const verified = field(list.array.items[0], "verified");
                        if (verified != .bool or (!verified.bool and !self.allow_pending_breakpoint)) return error.UnverifiedBreakpoint;
                        self.breakpoint_ok = true;
                        return .configure;
                    },
                    4 => {
                        if (!self.initialized_event or (self.has_breakpoint and !self.breakpoint_ok) or self.configuration_ok or !std.mem.eql(u8, reply.command, "configurationDone")) return error.InvalidDapMessage;
                        if (!reply.ok) return self.targetFailure();
                        self.configuration_ok = true;
                    },
                    else => return .ignore,
                }
                if (self.configuration_ok and self.target_ok) return .ready;
            },
            else => {},
        }
        return .ignore;
    }

    pub fn targetFailure(self: Startup) error{ AttachFailed, LaunchFailed } {
        return if (self.mode == .attach) error.AttachFailed else error.LaunchFailed;
    }
};

test "reject reverse requests and require the breakpoint before configuration" {
    const t = std.testing;
    const Packet = struct {
        fn decodeText(body: []const u8) !Message {
            const value = try std.json.parseFromSlice(Value, t.allocator, body, .{});
            defer value.deinit();
            return switch (try decode(value.value)) {
                .ignore => .ignore,
                else => error.UnexpectedMessage,
            };
        }
    };
    try t.expectError(error.InvalidDapMessage, Packet.decodeText("{\"type\":\"request\",\"command\":\"runInTerminal\"}"));
    var startup: Startup = .{};
    try t.expectError(error.InvalidDapMessage, startup.accept(.initialized));
    const capabilities = try std.json.parseFromSlice(Value, t.allocator, "{\"supportsConfigurationDoneRequest\":true}", .{});
    defer capabilities.deinit();
    try t.expectEqual(.launch, try startup.accept(.{ .response = .{ .id = 1, .command = "initialize", .ok = true, .body = capabilities.value } }));
    try t.expect(!startup.supports_stepping_granularity);
    try t.expectEqual(.breakpoint, try startup.accept(.initialized));
    try t.expectError(error.UnverifiedBreakpoint, startup.accept(.{ .response = .{ .id = 3, .command = "setBreakpoints", .ok = false, .body = .null } }));
    const deferred = try std.json.parseFromSlice(Value, t.allocator, "{\"breakpoints\":[{\"verified\":false}]}", .{});
    defer deferred.deinit();
    const pending: Message = .{ .response = .{ .id = 3, .command = "setBreakpoints", .ok = true, .body = deferred.value } };
    try t.expectError(error.UnverifiedBreakpoint, startup.accept(pending));
    var managed = startup;
    managed.allow_pending_breakpoint = true;
    try t.expectEqual(.configure, try managed.accept(pending));
    const breakpoint = try std.json.parseFromSlice(Value, t.allocator, "{\"breakpoints\":[{\"verified\":true}]}", .{});
    defer breakpoint.deinit();
    try t.expectEqual(.configure, try startup.accept(.{ .response = .{ .id = 3, .command = "setBreakpoints", .ok = true, .body = breakpoint.value } }));
    try t.expectEqual(.ignore, try startup.accept(.{ .response = .{ .id = 4, .command = "configurationDone", .ok = true, .body = .null } }));
    try t.expectEqual(.ready, try startup.accept(.{ .response = .{ .id = 2, .command = "launch", .ok = true, .body = .null } }));
}

test "attach is ready only after a successful attach and configuration" {
    const t = std.testing;
    const capabilities = try std.json.parseFromSlice(Value, t.allocator, "{\"supportsConfigurationDoneRequest\":true}", .{});
    defer capabilities.deinit();
    var startup: Startup = .{ .mode = .attach, .has_breakpoint = false };
    try t.expectEqual(.attach, try startup.accept(.{ .response = .{ .id = 1, .command = "initialize", .ok = true, .body = capabilities.value } }));
    try t.expectEqual(.configure, try startup.accept(.initialized));
    try t.expectError(error.InvalidDapMessage, startup.accept(.{ .response = .{ .id = 3, .command = "setBreakpoints", .ok = true, .body = .null } }));
    try t.expectEqual(.ignore, try startup.accept(.{ .response = .{ .id = 4, .command = "configurationDone", .ok = true, .body = .null } }));
    try t.expectError(error.InvalidDapMessage, startup.accept(.{ .response = .{ .id = 2, .command = "launch", .ok = true, .body = .null } }));
    try t.expectError(error.AttachFailed, startup.accept(.{ .response = .{ .id = 2, .command = "attach", .ok = false, .body = .null } }));
    try t.expectEqual(.ready, try startup.accept(.{ .response = .{ .id = 2, .command = "attach", .ok = true, .body = .null } }));

    // LLDB DAP can acknowledge attach before the initialized event.
    startup = .{ .mode = .attach, .has_breakpoint = false };
    _ = try startup.accept(.{ .response = .{ .id = 1, .command = "initialize", .ok = true, .body = capabilities.value } });
    try t.expectEqual(.ignore, try startup.accept(.{ .response = .{ .id = 2, .command = "attach", .ok = true, .body = .null } }));
    try t.expectEqual(.configure, try startup.accept(.initialized));
    try t.expectEqual(.ready, try startup.accept(.{ .response = .{ .id = 4, .command = "configurationDone", .ok = true, .body = .null } }));
}

test "attach disconnect never requests termination" {
    const t = std.testing;
    var buffer: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try disconnect(t.allocator, &out, first_resume, .attach, t.io, null);
    var input = std.Io.Reader.fixed(out.buffered());
    var body: [256]u8 = undefined;
    var frames = proc.StdioReader.init(&input, &body);
    const parsed = try std.json.parseFromSlice(Value, t.allocator, (try frames.next()).?, .{});
    defer parsed.deinit();
    try t.expectEqualStrings("disconnect", text(field(parsed.value, "command")));
    const terminate = field(field(parsed.value, "arguments"), "terminateDebuggee");
    try t.expect(terminate == .bool and !terminate.bool);
}

test "debugger step capabilities and checked responses" {
    const t = std.testing;
    var startup: Startup = .{};
    const capabilities = try std.json.parseFromSlice(Value, t.allocator, "{\"supportsConfigurationDoneRequest\":true,\"supportsSteppingGranularity\":true}", .{});
    defer capabilities.deinit();
    try t.expect(!startup.supports_stepping_granularity);
    try t.expectEqual(.launch, try startup.accept(.{ .response = .{ .id = 1, .command = "initialize", .ok = true, .body = capabilities.value } }));
    try t.expect(startup.supports_stepping_granularity);

    const pending: PendingResume = .{ .id = first_resume, .action = .step_in };
    try t.expect(!try pending.accept(.{ .stopped = .{ .thread = 7, .breakpoint = false } }));
    var reply: Message = .{ .response = .{ .id = first_resume + 1, .command = "stepIn", .ok = true, .body = .null } };
    try t.expect(!try pending.accept(reply));
    reply.response.id = first_resume;
    reply.response.command = "stepOut";
    try t.expectError(error.ResumeFailed, pending.accept(reply));
    reply.response.command = "stepIn";
    reply.response.ok = false;
    try t.expectError(error.ResumeFailed, pending.accept(reply));
    reply.response.ok = true;
    try t.expect(try pending.accept(reply));
}

test "debugger step request omits unsupported granularity and never adds it to continue" {
    const t = std.testing;
    const Case = struct { action: Resume, command: []const u8, granularity: ?[]const u8, expected: []const u8 };
    for ([_]Case{
        .{ .action = .next, .command = "next", .granularity = "statement", .expected = "statement" },
        .{ .action = .step_in, .command = "stepIn", .granularity = "instruction", .expected = "instruction" },
        .{ .action = .step_out, .command = "stepOut", .granularity = "line", .expected = "line" },
        .{ .action = .next, .command = "next", .granularity = null, .expected = "" },
        .{ .action = .continue_target, .command = "continue", .granularity = "line", .expected = "" },
    }) |case| {
        var buffer: [512]u8 = undefined;
        var out = std.Io.Writer.fixed(&buffer);
        const pending: PendingResume = .{ .id = first_resume, .action = case.action };
        try pending.sendRequest(t.allocator, &out, t.io, null, 7, case.granularity);
        var input = std.Io.Reader.fixed(out.buffered());
        var body: [512]u8 = undefined;
        var frames = proc.StdioReader.init(&input, &body);
        const parsed = try std.json.parseFromSlice(Value, t.allocator, (try frames.next()).?, .{});
        defer parsed.deinit();
        try t.expectEqualStrings(case.command, text(field(parsed.value, "command")));
        const args = field(parsed.value, "arguments");
        try t.expectEqual(@as(?u32, 7), positive(field(args, "threadId")));
        try t.expectEqualStrings(case.expected, text(field(args, "granularity")));
        if (case.expected.len == 0) try t.expect(!args.object.contains("granularity"));
    }
}

test "debugger step supports Node thread zero without accepting zero request IDs" {
    const t = std.testing;
    const event = try std.json.parseFromSlice(Value, t.allocator,
        \\{"type":"event","event":"stopped","body":{"threadId":0,"reason":"breakpoint"}}
    , .{});
    defer event.deinit();
    const message = try decode(event.value);
    try t.expectEqual(@as(u32, 0), message.stopped.thread);
    try t.expect(message.stopped.breakpoint);
    const reply = try std.json.parseFromSlice(Value, t.allocator,
        \\{"type":"response","request_seq":0,"command":"continue","success":true}
    , .{});
    defer reply.deinit();
    try t.expectError(error.InvalidDapMessage, decode(reply.value));
}
