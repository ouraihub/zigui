//! Inspect only the stopped thread and first frame of an approved local session.
const std = @import("std");
const wire = @import("protocol.zig");
const Trace = @import("log.zig").Trace;
const data = @import("autocode_debugger_trace").inspection;
const Value = std.json.Value;
const field = wire.field;
const text = wire.text;
const positive = wire.positive;

pub const Inspect = struct {
    snapshot: data.Snapshot = .{},
    pending: ?struct { id: u32, stage: Stage } = null,

    const Stage = enum { stackTrace, scopes, variables };
    const Query = union(Stage) { stackTrace: u32, scopes: u32, variables: u32 };

    pub fn clear(self: *Inspect) void {
        self.pending = null;
        self.snapshot.clearStopped();
    }

    pub fn stopped(
        self: *Inspect,
        thread: u32,
        io: std.Io,
        a: std.mem.Allocator,
        writer: *std.Io.Writer,
        log: *Trace,
        seq: *u32,
    ) !void {
        self.clear();
        self.snapshot.thread = thread;
        self.snapshot.stack = .loading;
        self.snapshot.locals = .loading;
        try self.send(.{ .stackTrace = thread }, io, a, writer, log, seq);
    }

    fn send(
        self: *Inspect,
        query: Query,
        io: std.Io,
        a: std.mem.Allocator,
        writer: *std.Io.Writer,
        log: *Trace,
        seq: *u32,
    ) !void {
        if (seq.* >= std.math.maxInt(i32)) return error.InvalidDapMessage;
        const id = seq.*;
        seq.* += 1;
        const stage = std.meta.activeTag(query);
        self.pending = .{ .stage = stage, .id = id };
        switch (query) {
            .stackTrace => |thread| try wire.send(a, writer, id, @tagName(stage), .{ .threadId = thread, .levels = self.snapshot.frames.len }, io, log),
            .scopes => |frame| try wire.send(a, writer, id, @tagName(stage), .{ .frameId = frame }, io, log),
            .variables => |reference| try wire.send(a, writer, id, @tagName(stage), .{ .variablesReference = reference, .start = 0, .count = self.snapshot.variables.len }, io, log),
        }
    }

    pub fn receive(
        self: *Inspect,
        message: wire.Message,
        io: std.Io,
        a: std.mem.Allocator,
        writer: *std.Io.Writer,
        log: *Trace,
        seq: *u32,
    ) !bool {
        const pending = self.pending orelse return false;
        if (message != .response or message.response.id != pending.id) return false;
        self.pending = null;
        const result = message.response;
        if (!result.ok or !std.mem.eql(u8, result.command, @tagName(pending.stage))) {
            if (pending.stage == .stackTrace) self.snapshot.stack = .unavailable;
            self.snapshot.locals = .unavailable;
        } else if (self.parse(pending.stage, result.body)) |query| {
            try self.send(query, io, a, writer, log, seq);
        }
        return true;
    }

    fn parse(self: *Inspect, stage: Stage, body: Value) ?Query {
        const snapshot = &self.snapshot;
        switch (stage) {
            .stackTrace => {
                const rows = items(field(body, "stackFrames")) orelse {
                    snapshot.stack = .unavailable;
                    snapshot.locals = .unavailable;
                    return null;
                };
                for (rows[0..@min(rows.len, snapshot.frames.len)]) |row| {
                    if (row != .object) continue;
                    var frame: data.Frame = .{};
                    frame.name.set(text(field(row, "name")));
                    // Never resolve or open a path supplied by the adapter.
                    const source = text(field(field(row, "source"), "name"));
                    if (source.len != 0 and std.mem.indexOfAny(u8, source, "/\\:") == null) frame.source.set(source);
                    frame.line = positive(field(row, "line"));
                    snapshot.frames[snapshot.frame_count] = frame;
                    snapshot.frame_count += 1;
                }
                snapshot.stack = .ready;
                if (rows.len > 0) {
                    const id = field(rows[0], "id");
                    if (id == .integer and id.integer >= 0 and id.integer <= std.math.maxInt(i32)) return .{ .scopes = @intCast(id.integer) };
                }
                snapshot.locals = .unavailable;
            },
            .scopes => {
                const rows = items(field(body, "scopes")) orelse {
                    snapshot.locals = .unavailable;
                    return null;
                };
                for (rows[0..@min(rows.len, 16)]) |row| {
                    const expensive = field(row, "expensive");
                    if (expensive == .bool and expensive.bool) continue;
                    const hint = text(field(row, "presentationHint"));
                    const name = text(field(row, "name"));
                    if (!std.mem.eql(u8, hint, "locals") and !std.ascii.eqlIgnoreCase(name, "Locals") and !std.ascii.eqlIgnoreCase(name, "Local")) continue;
                    if (positive(field(row, "variablesReference"))) |reference| return .{ .variables = reference };
                }
                snapshot.locals = .ready;
            },
            .variables => {
                const rows = items(field(body, "variables")) orelse {
                    snapshot.locals = .unavailable;
                    return null;
                };
                for (rows[0..@min(rows.len, snapshot.variables.len)]) |row| {
                    if (row != .object) continue;
                    var variable: data.Variable = .{};
                    variable.name.set(text(field(row, "name")));
                    variable.value.set(text(field(row, "value")));
                    snapshot.variables[snapshot.variable_count] = variable;
                    snapshot.variable_count += 1;
                }
                snapshot.locals = .ready;
            },
        }
        return null;
    }
};

fn items(value: Value) ?[]const Value {
    return if (value == .array) value.array.items else null;
}

test "debugger inspection uses the first frame and rejects stale replies" {
    const t = std.testing;
    var output: std.Io.Writer.Allocating = .init(t.allocator);
    defer output.deinit();
    var log: Trace = .{};
    var model: Inspect = .{};
    var seq: u32 = 5;
    try model.stopped(7, t.io, t.allocator, &output.writer, &log, &seq);
    const frames = try std.json.parseFromSlice(Value, t.allocator, "{\"stackFrames\":[{\"id\":0,\"name\":\"main\",\"source\":{\"name\":\"a.c\",\"path\":\"private.txt\"},\"line\":7}]}", .{});
    defer frames.deinit();
    const reply: wire.Message = .{ .response = .{ .id = 5, .command = "stackTrace", .ok = true, .body = frames.value } };
    try t.expect(try model.receive(reply, t.io, t.allocator, &output.writer, &log, &seq));
    try t.expectEqualStrings("a.c", model.snapshot.frames[0].source.text());
    try t.expect(std.mem.find(u8, output.written(), "\"frameId\":0") != null);
    const scopes = try std.json.parseFromSlice(Value, t.allocator, "{\"scopes\":[{\"name\":\"Registers\",\"variablesReference\":9},{\"name\":\"Locals\",\"variablesReference\":10}]}", .{});
    defer scopes.deinit();
    try t.expect(try model.receive(.{ .response = .{ .id = 6, .command = "scopes", .ok = true, .body = scopes.value } }, t.io, t.allocator, &output.writer, &log, &seq));
    try t.expect(std.mem.find(u8, output.written(), "\"variablesReference\":10") != null);
    const values = try std.json.parseFromSlice(Value, t.allocator, "{\"variables\":[{\"name\":\"counter\",\"value\":\"4\"}]}", .{});
    defer values.deinit();
    const vars: wire.Message = .{ .response = .{ .id = 7, .command = "variables", .ok = true, .body = values.value } };
    try t.expect(try model.receive(vars, t.io, t.allocator, &output.writer, &log, &seq));
    try t.expectEqualStrings("4", model.snapshot.variables[0].value.text());
    model.clear();
    try t.expect(!try model.receive(vars, t.io, t.allocator, &output.writer, &log, &seq));
    try t.expectEqual(@as(usize, 0), model.snapshot.variable_count);
}
