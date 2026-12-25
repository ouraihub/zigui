//! Root DAP handshake for one local js-debug target. The child reuses the ordinary DAP loop.
const std = @import("std");
const proc = @import("zigui_proc");
const wire = @import("../../../features/debugger/protocol.zig");
const launch = @import("launch.zig");
const Trace = @import("../../../features/debugger/log.zig").Trace;
const tcp = @import("tcp.zig");
const eq = std.mem.eql;

/// Only the pending target token is forwarded; adapter-supplied commands and paths are not.
pub const Target = struct {
    token: [256]u8 = undefined,
    len: usize = 0,

    fn parse(value: std.json.Value, mode: wire.Mode, expected_kind: []const u8) !Target {
        if (!eq(u8, wire.text(wire.field(value, "type")), "request") or
            !eq(u8, wire.text(wire.field(value, "command")), "startDebugging"))
            return error.InvalidDapMessage;
        const args = wire.field(value, "arguments");
        const config = wire.field(args, "configuration");
        const kind = wire.text(wire.field(config, "type"));
        const request = wire.text(wire.field(args, "request"));
        // js-debug also labels an Inspector-backed child as launch. The host retains
        // the original mode for all lifecycle decisions and sends only the target token.
        if (!(eq(u8, request, "launch") or (mode == .attach and eq(u8, request, "attach"))) or
            !eq(u8, kind, expected_kind)) return error.InvalidDapMessage;
        const token = wire.text(wire.field(config, "__pendingTargetId"));
        var target: Target = .{};
        if (token.len == 0 or token.len > target.token.len) return error.InvalidDapMessage;
        for (token) |ch| if (ch < 32 or ch == 127) return error.InvalidDapMessage;
        @memcpy(target.token[0..token.len], token);
        target.len = token.len;
        return target;
    }

    /// Send only the token and fixed Node type to the child endpoint.
    pub fn start(self: *const Target, mode: wire.Mode, p: *const launch.Preparation, out: *std.Io.Writer, log: *Trace) !void {
        try wire.send(p.gpa, out, 2, @tagName(mode), .{
            .type = p.adapter.id(),
            .__pendingTargetId = self.token[0..self.len],
        }, p.io, log);
    }
};

/// Boot the root connection and accept its single child request within the startup deadline.
pub fn boot(p: *const launch.Preparation, plan: *const launch.Plan, c: *tcp.Connection, log: *Trace, stop: *const fn (*anyopaque) bool, ctx: *anyopaque, timeout: u64) !Target {
    const mode: wire.Mode = if (p.attach == null) .launch else .attach;
    const scratch = try p.gpa.alloc(u8, wire.max_body);
    defer p.gpa.free(scratch);
    var frames = proc.StdioReader.init(&c.reader, scratch);
    var state: wire.Startup = .{ .mode = mode, .has_breakpoint = false };
    try wire.initialize(p.gpa, &c.writer, p.io, log, plan.adapter_profile.id(), true);
    const deadline = GetTickCount64() + timeout;
    while (!stop(ctx)) {
        if (GetTickCount64() >= deadline) return error.TcpTimeout;
        if (c.reader.bufferedLen() == 0 and !try tcp.Connection.ready(c)) {
            try p.io.sleep(.fromMilliseconds(20), .awake);
            continue;
        }
        const bytes = try frames.next() orelse return error.AdapterExited;
        const parsed = try std.json.parseFromSlice(std.json.Value, p.gpa, bytes, .{ .max_value_len = wire.max_body });
        defer parsed.deinit();
        const value = parsed.value;
        log.received(p.io, value, bytes.len);
        if (eq(u8, wire.text(wire.field(value, "type")), "request")) {
            if (!state.initialized_event) return error.InvalidDapMessage;
            const target = try Target.parse(value, mode, plan.adapter_profile.id());
            const seq = wire.positive(wire.field(value, "seq")) orelse return error.InvalidDapMessage;
            try wire.acceptChild(p.gpa, &c.writer, seq);
            return target;
        }
        const msg = try wire.decode(value);
        if (msg == .ended) return state.targetFailure();
        switch (try state.accept(msg)) {
            .launch => {
                const pinned = try p.pinRoot();
                defer pinned.close(p.io);
                if (stop(ctx)) return error.Canceled;
                try launch.sendLaunch(plan, p.gpa, &c.writer, p.io, log);
            },
            .attach => {
                const selected = p.attach.?;
                try selected.recheck(p.gpa, p.io, p.root, p.inode);
                if (stop(ctx)) return error.Canceled;
                try launch.sendAttach(plan, selected.entry.pid, p.gpa, &c.writer, p.io, log);
            },
            .configure => try wire.send(p.gpa, &c.writer, 4, "configurationDone", struct {}{}, p.io, log),
            else => {},
        }
    }
    return error.Canceled;
}

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

test "attach Node accepts an Inspector child token but rejects a mismatched request" {
    const t = std.testing;
    const doc = try std.json.parseFromSlice(std.json.Value, t.allocator,
        \\{"type":"request","command":"startDebugging","arguments":{"request":"launch","configuration":{"type":"pwa-node","__pendingTargetId":"one","program":"ignored"}}}
    , .{});
    defer doc.deinit();
    const target = try Target.parse(doc.value, .attach, "pwa-node");
    const invalid = try std.json.parseFromSlice(std.json.Value, t.allocator,
        \\{"type":"request","command":"startDebugging","arguments":{"request":"attach","configuration":{"type":"pwa-node","__pendingTargetId":"one"}}}
    , .{});
    defer invalid.deinit();
    try t.expectError(error.InvalidDapMessage, Target.parse(invalid.value, .launch, "pwa-node"));
    try t.expectError(error.InvalidDapMessage, Target.parse(doc.value, .attach, "pwa-chrome"));
    try t.expectEqualStrings("one", target.token[0..target.len]);
}
