const std = @import("std");
const api = @import("../model/types.zig");
const Io = std.Io;
const Error = api.FireError;

pub fn Execution(comptime M: type, comptime immediate: bool) type {
    const S = M.State;
    const count = std.enums.EnumIndexer(S).count;
    const Change = M.Transition;
    return struct {
        machine: *M,
        io: ?Io,
        const Self = @This();

        pub fn lifecycle(self: Self, activate: bool) Error!void {
            const m = self.machine;
            if (m.firing or m.in_lifecycle) return error.Reentrant;
            m.in_lifecycle = true;
            defer m.in_lifecycle = false;
            var path: [count]S = undefined;
            var len: usize = 0;
            var current: ?S = m.state();
            while (current) |s| : (current = m.definition.node(s).parent) {
                path[len] = s;
                len += 1;
            }
            const hooks = m.definition.hooks.items();
            for (0..len) |i| {
                const n = m.definition.node(path[if (activate) len - 1 - i else i]);
                var cursor = if (activate) n.activate else n.deactivate;
                while (cursor) |j| : (cursor = hooks[j].next) {
                    switch (hooks[j].callback.lifecycle) {
                        .sync => |run| run(m.context),
                        .task => |run| {
                            const io = self.io orelse return error.AsyncRequired;
                            var task = run(m.context, io);
                            try task.await(io);
                        },
                    }
                }
            }
        }

        fn actions(self: Self, head: ?usize, change: *const Change) Error!void {
            const m = self.machine;
            const hooks = m.definition.hooks.items();
            var cursor = head;
            while (cursor) |i| : (cursor = hooks[i].next) {
                const hook = &hooks[i];
                if (hook.trigger) |trigger| {
                    if (trigger != M.tag(change.event)) continue;
                }
                try m.invoke(hook.callback.action, change, self.io);
            }
        }

        pub fn apply(self: Self, source: S, i: usize, event: *const M.Input) Error!api.FireResult {
            const m = self.machine;
            const rule = &m.definition.rules()[i];
            var change: Change = .{ .from = source, .to = source, .event = event };
            switch (rule.effect) {
                .ignore => return .ignored,
                .internal => |action| {
                    try m.invoke(action, &change, self.io);
                    return .internal;
                },
                .external => |to| {
                    if (to == source) return .ignored;
                    change.to = to;
                },
                .dynamic => |pick| switch (pick) {
                    .sync => |run| change.to = run(m.context, event),
                    .task => |run| {
                        if (self.io) |io| return self.dynamic(run, change, io);
                        if (m.sync_call) |call| return self.dynamic(run, change, call.io);
                        // No detached work on the ordinary stack-borrowing API. Io.async
                        // runs inline here; SyncCall supplies a concurrent scheduler instead.
                        if (@import("builtin").os.tag == .freestanding) return error.AsyncRequired;
                        var inline_io: Io.Threaded = .init_single_threaded;
                        return self.dynamic(run, change, inline_io.io());
                    },
                },
                .reentry => change.to = rule.from,
            }
            try self.commit(change, rule.effect == .reentry);
            return .ok;
        }

        fn dynamic(
            self: Self,
            run: M.AsyncSelector,
            current: Change,
            io: Io,
        ) Error!api.FireResult {
            var change = current;
            var task = run(self.machine.context, change.event, io);
            self.machine.beforeAwait(task.any_future != null);
            change.to = try task.await(io);
            const execution: Self = .{ .machine = self.machine, .io = io };
            try execution.commit(change, false);
            return .ok;
        }

        fn depth(self: Self, s: S) usize {
            var n: usize = 0;
            var cursor = self.machine.definition.node(s).parent;
            while (cursor) |p| : (cursor = self.machine.definition.node(p).parent) n += 1;
            return n;
        }

        fn commit(self: Self, original: Change, explicit_reentry: bool) Error!void {
            var change = original;
            const reentry = explicit_reentry or original.from == original.to;
            const m = self.machine;
            const d = m.definition;
            var left: ?S = change.from;
            var right: ?S = change.to;
            var up = self.depth(change.from);
            var down = self.depth(change.to);
            var path: [count]S = undefined;
            var len: usize = 0;
            // The common ancestor stays active except on explicit reentry.
            while (left != right or (reentry and left == change.to)) {
                const exit = up >= down;
                const enter = down >= up;
                if (exit) {
                    const n = d.node(left.?);
                    // An inherited reentry exits the child first, then restarts its parent.
                    if (explicit_reentry and left == change.to) change.from = change.to;
                    try self.actions(n.exit, &change);
                    left = n.parent;
                    up -|= 1;
                }
                if (enter) {
                    path[len] = right.?;
                    len += 1;
                    right = d.node(right.?).parent;
                    down -|= 1;
                }
            }
            if (!explicit_reentry) m.setState(change.to);
            try m.callbacks.notify(m, .transitioned, &change, self.io);
            while (len != 0) {
                len -= 1;
                try self.actions(d.node(path[len]).enter, &change);
            }
            var completed = change;
            // Initial steps notify each edge, but only the final leaf is written back.
            if (immediate and m.state() != change.to) {
                completed.to = m.state();
            } else {
                while (d.node(completed.to).initial_child) |child| {
                    const step: Change = .{
                        .from = completed.to,
                        .to = child,
                        .event = change.event,
                    };
                    try m.callbacks.notify(m, .transitioned, &step, self.io);
                    completed.to = child;
                    if (!self.includes(child, completed.from))
                        try self.actions(d.node(child).enter, &completed);
                    if (immediate and m.state() != change.to) {
                        completed.to = m.state();
                        break;
                    }
                }
            }
            if (explicit_reentry) {
                try m.callbacks.notify(m, .completed, &change, self.io);
                m.setState(completed.to);
            } else {
                const stored = if (immediate) m.state() else change.to;
                if (stored != completed.to) m.setState(completed.to);
                try m.callbacks.notify(m, .completed, &completed, self.io);
            }
        }

        fn includes(self: Self, ancestor: S, source: S) bool {
            var cursor: ?S = source;
            while (cursor) |s| : (cursor = self.machine.definition.node(s).parent) {
                if (ancestor == s) return true;
            }
            return false;
        }
    };
}
