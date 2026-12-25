const std = @import("std");

pub const Description = struct {
    name: []const u8 = "Function",
    description: ?[]const u8 = null,
};

pub fn GuardClause(comptime M: type) type {
    return struct {
        condition: M.Condition,
        name: []const u8 = "Function",
        description: ?[]const u8 = null,

        pub fn label(self: @This()) []const u8 {
            return self.description orelse self.name;
        }
    };
}

pub fn Hook(comptime M: type) type {
    return struct {
        callback: union(enum) { action: M.Operation, lifecycle: M.Lifecycle },
        trigger: ?M.Trigger = null,
        name: []const u8 = "Function",
        description: ?[]const u8 = null,
        next: ?usize = null,

        pub fn label(self: *const @This()) []const u8 {
            return self.description orelse self.name;
        }
    };
}

pub fn Rule(comptime M: type) type {
    return struct {
        from: M.State,
        trigger: M.Trigger,
        guard: ?M.Condition = null,
        guards: []const M.GuardClause = &.{},
        name: []const u8 = "Function",
        description: ?[]const u8 = null,
        destinations: []const M.PossibleDestination = &.{},
        effect: union(enum) {
            external: M.State,
            dynamic: M.Destination,
            reentry,
            internal: M.Operation,
            ignore,
        },
        next: ?usize = null,

        pub fn guardCount(self: *const @This()) usize {
            return if (self.guard != null) 1 else self.guards.len;
        }

        pub fn guardAt(self: *const @This(), i: usize) M.GuardClause {
            if (self.guard) |condition| {
                std.debug.assert(i == 0);
                return .{ .condition = condition };
            }
            return self.guards[i];
        }

        pub fn label(self: *const @This()) []const u8 {
            return self.description orelse self.name;
        }

        pub fn hasAsyncGuard(self: *const @This()) bool {
            if (self.guard) |g| return g == .task;
            for (self.guards) |g| if (g.condition == .task) return true;
            return false;
        }
    };
}
