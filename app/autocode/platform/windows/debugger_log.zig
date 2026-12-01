//! In-memory DAP trace. Only allowlisted protocol metadata crosses into the UI.
const std = @import("std");
const model = @import("autocode_debugger_trace");
pub const capacity = model.capacity;
pub const Entry = model.Entry;
const Value = std.json.Value;

pub const Trace = struct {
    enabled: bool = false,
    mutex: std.Io.Mutex = .init,
    entries: [capacity]Entry = undefined,
    first: usize = 0,
    count: usize = 0,

    pub fn sent(self: *Trace, io: std.Io, command: []const u8, seq: u32, bytes: usize) void {
        self.append(io, .{ .direction = .sent, .kind = .request, .name = name(command), .seq = std.math.cast(u31, seq), .bytes = bytes });
    }

    pub fn received(self: *Trace, io: std.Io, value: Value, bytes: usize) void {
        const kind = std.meta.stringToEnum(@FieldType(Entry, "kind"), text(field(value, "type"))) orelse .unknown;
        const seq = field(value, if (kind == .response) "request_seq" else "seq");
        const success = field(value, "success");
        self.append(io, .{
            .direction = .received,
            .kind = kind,
            .name = name(text(field(value, if (kind == .event) "event" else "command"))),
            .seq = if (seq == .integer) std.math.cast(u31, seq.integer) else null,
            .bytes = bytes,
            .success = if (kind == .response and success == .bool) success.bool else null,
        });
    }

    fn append(self: *Trace, io: std.Io, entry: Entry) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.enabled) return;
        self.entries[(self.first + self.count) % capacity] = entry;
        if (self.count == capacity) self.first = (self.first + 1) % capacity else self.count += 1;
    }

    pub fn setEnabled(self: *Trace, io: std.Io, enabled: bool) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.enabled = enabled;
        if (!enabled) {
            self.first = 0;
            self.count = 0;
        }
    }

    pub fn snapshot(self: *Trace, io: std.Io, target: *[capacity]Entry) []const Entry {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const head = @min(self.count, capacity - self.first);
        @memcpy(target[0..head], self.entries[self.first..][0..head]);
        @memcpy(target[head..self.count], self.entries[0 .. self.count - head]);
        return target[0..self.count];
    }
};

fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}
fn text(value: Value) []const u8 {
    return if (value == .string) value.string else "";
}
fn name(value: []const u8) model.Name {
    return std.meta.stringToEnum(model.Name, value) orelse .other;
}

test "debugger trace bounds records, ignores payload and disables capture" {
    const t = std.testing;
    var trace: Trace = .{};
    var result: [capacity]Entry = undefined;
    trace.sent(t.io, "launch", 1, 25);
    try t.expectEqual(0, trace.snapshot(t.io, &result).len);
    trace.setEnabled(t.io, true);
    for (0..capacity + 4) |i| trace.sent(t.io, "launch", @intCast(i), 25);
    const incoming = try std.json.parseFromSlice(Value, t.allocator, "{\"type\":\"event\",\"event\":\"private adapter text\",\"body\":{\"secret\":\"private\"}}", .{});
    defer incoming.deinit();
    trace.received(t.io, incoming.value, 63);
    const rows = trace.snapshot(t.io, &result);
    try t.expectEqual(capacity, rows.len);
    try t.expectEqual(@as(?u31, 5), rows[0].seq);
    try t.expectEqualDeep(Entry{ .direction = .received, .kind = .event, .name = .other, .seq = null, .bytes = 63 }, rows[capacity - 1]);
    trace.setEnabled(t.io, false);
    trace.sent(t.io, "next", 6, 25);
    try t.expectEqual(0, trace.snapshot(t.io, &result).len);
}
