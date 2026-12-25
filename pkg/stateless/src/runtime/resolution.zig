const std = @import("std");
const api = @import("../model/types.zig");
const Io = std.Io;

pub const Selection = union(enum) { matched: usize, rejected, absent };

/// Labels borrow the definition, never the event. No allocations during guard evaluation.
pub fn Diagnostics(comptime M: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();
        source: M.State,
        trigger: M.Trigger,
        declared_in: ?M.State = null,
        labels: [capacity][]const u8 = undefined,
        len: usize = 0,
        truncated: bool = false,

        /// null = no rule, empty = permitted, nonempty = rejected.
        pub fn unmet(self: *const Self) ?[]const []const u8 {
            if (self.declared_in == null) return null;
            return self.labels[0..self.len];
        }

        fn reset(self: *Self, state: M.State) void {
            self.declared_in = state;
            self.len = 0;
            self.truncated = false;
        }

        fn append(self: *Self, label: []const u8) void {
            for (self.labels[0..self.len]) |prior| if (std.mem.eql(u8, prior, label)) return;
            if (self.len == capacity) {
                self.truncated = true;
                return;
            }
            self.labels[self.len] = label;
            self.len += 1;
        }
    };
}

const Matches = struct {
    first: ?usize = null,
    ambiguous: bool = false,
    fn add(self: *Matches, i: usize) void {
        if (self.first == null) self.first = i else self.ambiguous = true;
    }
};

pub fn resolve(
    comptime M: type,
    m: *const M,
    source: M.State,
    event: *const M.Input,
    io: ?Io,
    report: ?*M.Diagnostics,
) api.QueryError!Selection {
    const trigger = M.tag(event);
    if (report) |r| r.* = .{ .source = source, .trigger = trigger };
    const rules = m.definition.rules();
    var rejected = false;
    var level: ?M.State = source;
    while (level) |s| : (level = m.definition.node(s).parent) {
        const node = m.definition.node(s);
        var sync: Matches = .{};
        var deferred: Matches = .{};
        var local = false;
        // v5 evaluates both groups, sync first. Only the winning group's ambiguity matters.
        for ([_]bool{ false, true }) |async_group| {
            if (async_group and !node.async_guards) break;
            var cursor = node.first;
            while (cursor) |i| : (cursor = rules[i].next) {
                const rule = &rules[i];
                if (rule.trigger != trigger or rule.hasAsyncGuard() != async_group) continue;
                if (!local) {
                    local = true;
                    if (report) |r| r.reset(s);
                }
                var open = true;
                for (0..rule.guardCount()) |j| {
                    const clause = rule.guardAt(j);
                    const accepted = switch (clause.condition) {
                        .sync => |run| run(m.context, event),
                        .task => |run| blk: {
                            const scheduler = io orelse return error.AsyncRequired;
                            var task = run(m.context, event, scheduler);
                            break :blk try task.await(scheduler);
                        },
                    };
                    if (!accepted) {
                        if (report) |r| r.append(clause.label());
                        open = false;
                    }
                }
                if (open) {
                    if (async_group) deferred.add(i) else sync.add(i);
                } else rejected = true;
            }
        }
        const winner = if (sync.first != null) sync else deferred;
        if (winner.ambiguous) return error.AmbiguousTransition;
        if (winner.first) |i| {
            if (report) |r| r.reset(s);
            return .{ .matched = i };
        }
    }
    return if (rejected) .rejected else .absent;
}
