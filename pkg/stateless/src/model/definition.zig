const std = @import("std");
const api = @import("types.zig");
const Error = api.ConfigError;
const Table = @import("table.zig").Table;
const descriptors = @import("descriptors.zig");

pub fn Definition(comptime Machine: type, comptime options: api.Options) type {
    const S = Machine.State;
    const T = Machine.Trigger;
    const Guard = Machine.Guard;
    const Action = Machine.Action;
    const Index = std.enums.EnumIndexer(S);
    const dynamic = options.mode == .dynamic;
    const Node = struct {
        configured: bool = false,
        async_guards: bool = false,
        parent: ?S = null,
        initial_child: ?S = null,
        first: ?usize = null,
        enter: ?usize = null,
        exit: ?usize = null,
        activate: ?usize = null,
        deactivate: ?usize = null,
    };
    const Hook = descriptors.Hook(Machine);
    const Rule = descriptors.Rule(Machine);

    return struct {
        const Self = @This();
        initial: S,
        nodes: [Index.count]Node = @splat(.{}),
        storage: Table(Rule, dynamic, options.max_transitions),
        hooks: Table(Hook, dynamic, options.max_hooks),
        callbacks: Machine.Callbacks = .{},
        unhandled: ?Machine.Unhandled = null,
        result: ?Machine.Observer = null,
        sealed: bool = false,

        pub fn init(initial: S) Self {
            if (dynamic) @compileError("use initDynamic with an allocator");
            return .{ .initial = initial, .storage = .{}, .hooks = .{} };
        }

        pub fn initDynamic(initial: S, allocator: std.mem.Allocator) Self {
            if (!dynamic) @compileError("initDynamic requires .mode = .dynamic");
            return .{
                .initial = initial,
                .storage = .{ .allocator = allocator },
                .hooks = .{ .allocator = allocator },
            };
        }

        /// Destroy only after all machines borrowing this definition are finished.
        pub fn deinit(self: *Self) void {
            if (dynamic) {
                self.storage.deinit();
                self.hooks.deinit();
            }
            self.* = undefined;
        }

        pub fn rules(self: *const Self) []const Rule {
            return self.storage.items();
        }

        pub fn node(self: *const Self, state: S) *const Node {
            return &self.nodes[Index.indexOf(state)];
        }

        pub fn configure(self: *Self, state: S) Error!void {
            if (self.sealed) return error.Frozen;
            self.nodes[Index.indexOf(state)].configured = true;
        }

        pub fn getInfo(self: *const Self) Machine.Info {
            return Machine.Info.init(self);
        }

        /// All slices in a rule are borrowed for the lifetime of the definition.
        pub fn addRule(self: *Self, rule: Rule) Error!void {
            try self.add(rule);
        }

        pub fn permitAll(
            self: *Self,
            from: S,
            t: T,
            to: S,
            guards: []const Machine.GuardClause,
        ) Error!void {
            if (guards.len == 0) return error.InvalidRule;
            try self.add(.{
                .from = from,
                .trigger = t,
                .effect = .{ .external = to },
                .guards = guards,
            });
        }

        pub fn describeRule(self: *Self, meta: struct {
            name: []const u8 = "Function",
            description: ?[]const u8 = null,
            destinations: []const Machine.PossibleDestination = &.{},
        }) Error!void {
            if (self.sealed) return error.Frozen;
            const len = self.rules().len;
            if (len == 0) return error.MissingRule;
            const rule = self.storage.at(len - 1);
            if (meta.destinations.len != 0 and rule.effect != .dynamic) return error.InvalidRule;
            rule.name = meta.name;
            rule.description = meta.description;
            rule.destinations = meta.destinations;
        }

        pub fn describeHook(self: *Self, meta: descriptors.Description) Error!void {
            if (self.sealed) return error.Frozen;
            const len = self.hooks.items().len;
            if (len == 0) return error.MissingHook;
            const hook = self.hooks.at(len - 1);
            hook.name = meta.name;
            hook.description = meta.description;
        }

        fn add(self: *Self, rule: Rule) Error!void {
            if (self.sealed) return error.Frozen;
            if (rule.effect == .external and rule.effect.external == rule.from)
                return error.SelfTransition;
            if (rule.next != null or (rule.guard != null and rule.guards.len != 0) or
                (rule.destinations.len != 0 and rule.effect != .dynamic)) return error.InvalidRule;
            const head = &self.nodes[Index.indexOf(rule.from)].first;
            const previous = self.rules();
            var cursor = head.*;
            while (cursor) |i| {
                const old = &previous[i];
                const unconditional = old.guardCount() == 0 or rule.guardCount() == 0;
                if (old.trigger == rule.trigger and unconditional) return error.DuplicateRule;
                cursor = old.next;
            }
            const index = previous.len;
            try self.storage.append(rule);
            if (rule.hasAsyncGuard()) self.nodes[Index.indexOf(rule.from)].async_guards = true;
            // Preserve declaration order, including for asynchronous guards.
            var link = head;
            while (link.*) |i| link = &self.storage.at(i).next;
            link.* = index;
        }

        pub fn permit(self: *Self, from: S, trigger: T, to: S) Error!void {
            return self.permitIf(from, trigger, to, null);
        }

        fn condition(guard: ?Guard) ?Machine.Condition {
            return if (guard) |g| .{ .sync = g } else null;
        }

        pub fn permitIf(self: *Self, from: S, trigger: T, to: S, guard: ?Guard) Error!void {
            try self.route(from, trigger, to, condition(guard));
        }

        pub fn permitIfAsync(self: *Self, from: S, t: T, to: S, g: Machine.AsyncGuard) Error!void {
            try self.route(from, t, to, .{ .task = g });
        }

        fn route(self: *Self, from: S, t: T, to: S, guard: ?Machine.Condition) Error!void {
            try self.add(.{
                .from = from,
                .trigger = t,
                .effect = .{ .external = to },
                .guard = guard,
            });
        }

        pub fn permitDynamic(self: *Self, from: S, trigger: T, pick: Machine.Selector) Error!void {
            try self.permitDynamicIf(from, trigger, pick, null);
        }

        pub fn permitDynamicIf(
            self: *Self,
            from: S,
            trigger: T,
            pick: Machine.Selector,
            guard: ?Guard,
        ) Error!void {
            try self.select(from, trigger, .{ .sync = pick }, condition(guard));
        }

        pub fn permitDynamicAsync(
            self: *Self,
            from: S,
            trigger: T,
            pick: Machine.AsyncSelector,
        ) Error!void {
            try self.select(from, trigger, .{ .task = pick }, null);
        }

        pub fn select(
            self: *Self,
            from: S,
            trigger: T,
            pick: Machine.Destination,
            guard: ?Machine.Condition,
        ) Error!void {
            try self.add(.{
                .from = from,
                .trigger = trigger,
                .effect = .{ .dynamic = pick },
                .guard = guard,
            });
        }

        pub fn permitReentry(self: *Self, from: S, trigger: T) Error!void {
            try self.permitReentryIf(from, trigger, null);
        }

        pub fn permitReentryIf(self: *Self, from: S, t: T, guard: ?Guard) Error!void {
            const g = condition(guard);
            try self.add(.{ .from = from, .trigger = t, .effect = .reentry, .guard = g });
        }

        pub fn permitReentryIfAsync(self: *Self, from: S, t: T, g: Machine.AsyncGuard) Error!void {
            try self.add(.{
                .from = from,
                .trigger = t,
                .effect = .reentry,
                .guard = .{ .task = g },
            });
        }

        pub fn ignore(self: *Self, from: S, trigger: T) Error!void {
            try self.ignoreIf(from, trigger, null);
        }

        pub fn ignoreIf(self: *Self, from: S, t: T, guard: ?Guard) Error!void {
            const g = condition(guard);
            try self.add(.{ .from = from, .trigger = t, .effect = .ignore, .guard = g });
        }

        pub fn internal(self: *Self, from: S, trigger: T, action: Action) Error!void {
            try self.internalIf(from, trigger, action, null);
        }

        pub fn internalIf(self: *Self, from: S, t: T, action: Action, guard: ?Guard) Error!void {
            try self.handle(from, t, .{ .sync = action }, condition(guard));
        }

        pub fn internalAsync(self: *Self, from: S, t: T, action: Machine.AsyncAction) Error!void {
            try self.handle(from, t, .{ .task = action }, null);
        }

        pub fn handle(
            self: *Self,
            from: S,
            trigger: T,
            action: Machine.Operation,
            guard: ?Machine.Condition,
        ) Error!void {
            try self.add(.{
                .from = from,
                .trigger = trigger,
                .guard = guard,
                .effect = .{ .internal = action },
            });
        }

        fn attach(self: *Self, s: S, comptime field: []const u8, hook: Hook) Error!void {
            if (self.sealed) return error.Frozen;
            const index = self.hooks.items().len;
            try self.hooks.append(hook);
            self.nodes[Index.indexOf(s)].configured = true;
            var link = &@field(self.nodes[Index.indexOf(s)], field);
            while (link.*) |i| link = &self.hooks.at(i).next;
            link.* = index;
        }

        pub fn onEnter(self: *Self, s: S, action: Action) Error!void {
            try self.onEnterFrom(s, null, action);
        }

        pub fn onEnterFrom(self: *Self, s: S, trigger: ?T, action: Action) Error!void {
            try self.attach(s, "enter", .{
                .callback = .{ .action = .{ .sync = action } },
                .trigger = trigger,
            });
        }

        pub fn onEnterAsync(self: *Self, s: S, action: Machine.AsyncAction) Error!void {
            try self.onEnterFromAsync(s, null, action);
        }

        pub fn onEnterFromAsync(self: *Self, s: S, t: ?T, action: Machine.AsyncAction) Error!void {
            try self.attach(s, "enter", .{
                .callback = .{ .action = .{ .task = action } },
                .trigger = t,
            });
        }

        pub fn onExit(self: *Self, s: S, action: Action) Error!void {
            try self.attach(s, "exit", .{ .callback = .{ .action = .{ .sync = action } } });
        }

        pub fn onExitAsync(self: *Self, s: S, action: Machine.AsyncAction) Error!void {
            try self.attach(s, "exit", .{ .callback = .{ .action = .{ .task = action } } });
        }

        pub fn onActivate(self: *Self, s: S, action: Machine.LifecycleAction) Error!void {
            try self.attach(s, "activate", .{ .callback = .{ .lifecycle = .{ .sync = action } } });
        }

        pub fn onDeactivate(self: *Self, s: S, action: Machine.LifecycleAction) Error!void {
            const callback: Machine.Lifecycle = .{ .sync = action };
            try self.attach(s, "deactivate", .{ .callback = .{ .lifecycle = callback } });
        }

        pub fn onActivateAsync(self: *Self, s: S, action: Machine.AsyncLifecycle) Error!void {
            try self.attach(s, "activate", .{ .callback = .{ .lifecycle = .{ .task = action } } });
        }

        pub fn onDeactivateAsync(self: *Self, s: S, action: Machine.AsyncLifecycle) Error!void {
            const callback: Machine.Lifecycle = .{ .task = action };
            try self.attach(s, "deactivate", .{ .callback = .{ .lifecycle = callback } });
        }

        pub fn onTransitioned(self: *Self, action: Action) Error!void {
            if (self.sealed) return error.Frozen;
            try self.callbacks.register(.transitioned, .{ .sync = action });
        }

        pub fn onTransitionedAsync(self: *Self, action: Machine.AsyncAction) Error!void {
            if (self.sealed) return error.Frozen;
            try self.callbacks.register(.transitioned, .{ .task = action });
        }

        pub fn onTransitionCompleted(self: *Self, action: Action) Error!void {
            if (self.sealed) return error.Frozen;
            try self.callbacks.register(.completed, .{ .sync = action });
        }

        pub fn onTransitionCompletedAsync(self: *Self, action: Machine.AsyncAction) Error!void {
            if (self.sealed) return error.Frozen;
            try self.callbacks.register(.completed, .{ .task = action });
        }

        pub fn onResult(self: *Self, observer: Machine.Observer) Error!void {
            if (self.sealed) return error.Frozen;
            self.result = observer;
        }

        pub fn onUnhandledTrigger(self: *Self, action: Machine.Observer) Error!void {
            if (self.sealed) return error.Frozen;
            self.unhandled = .{ .sync = action };
        }

        pub fn onUnhandledTriggerAsync(self: *Self, action: Machine.AsyncObserver) Error!void {
            if (self.sealed) return error.Frozen;
            self.unhandled = .{ .task = action };
        }

        pub fn onUnhandledDetailed(self: *Self, action: Machine.DetailedObserver) Error!void {
            if (self.sealed) return error.Frozen;
            self.unhandled = .{ .detailed = action };
        }

        pub fn onUnhandledDetailedAsync(
            self: *Self,
            action: Machine.AsyncDetailedObserver,
        ) Error!void {
            if (self.sealed) return error.Frozen;
            self.unhandled = .{ .detailed_task = action };
        }

        pub fn substateOf(self: *Self, child: S, parent: S) Error!void {
            if (self.sealed) return error.Frozen;
            if (self.node(child).parent != null) return error.DuplicateParent;
            var cursor: ?S = parent;
            while (cursor) |s| : (cursor = self.node(s).parent) {
                if (s == child) return error.HierarchyCycle;
            }
            self.nodes[Index.indexOf(child)].parent = parent;
            self.nodes[Index.indexOf(child)].configured = true;
            self.nodes[Index.indexOf(parent)].configured = true;
        }

        pub fn initialTransition(self: *Self, parent: S, child: S) Error!void {
            if (self.sealed) return error.Frozen;
            const n = &self.nodes[Index.indexOf(parent)];
            if (n.initial_child != null) return error.DuplicateInitialTransition;
            if (parent == child) return error.InvalidInitialTransition;
            n.initial_child = child;
        }

        pub fn seal(self: *Self) Error!void {
            if (self.sealed) return;
            for (std.enums.values(S)) |s| {
                if (self.node(s).initial_child) |child| {
                    if (self.node(child).parent != s) return error.InvalidInitialTransition;
                }
            }
            if (options.check_reachability) try self.checkReachable();
            for (self.rules()) |*rule| {
                try self.configure(rule.from);
                if (rule.effect == .external) try self.configure(rule.effect.external);
                for (rule.destinations) |dest| try self.configure(dest.state);
            }
            self.sealed = true;
        }

        fn checkReachable(self: *const Self) Error!void {
            var seen: [Index.count]bool = @splat(false);
            var queue: [Index.count]S = undefined;
            queue[0] = self.initial;
            seen[Index.indexOf(self.initial)] = true;
            var count: usize = 1;
            var at: usize = 0;
            const entries = self.rules();
            while (at < count) : (at += 1) {
                const n = self.node(queue[at]);
                if (n.parent) |p| enqueue(p, &seen, &queue, &count);
                if (n.initial_child) |child| enqueue(child, &seen, &queue, &count);
                var cursor = n.first;
                while (cursor) |i| : (cursor = entries[i].next) {
                    switch (entries[i].effect) {
                        .external => |to| enqueue(to, &seen, &queue, &count),
                        // A runtime selector may return any state. Never execute it at seal time.
                        .dynamic => return,
                        else => {},
                    }
                }
            }
            if (count != Index.count) return error.UnreachableState;
        }

        fn enqueue(s: S, seen: []bool, queue: []S, count: *usize) void {
            const i = Index.indexOf(s);
            if (seen[i]) return;
            seen[i] = true;
            queue[count.*] = s;
            count.* += 1;
        }

        pub fn writeMermaid(
            self: *const Self,
            writer: *std.Io.Writer,
            direction: ?api.MermaidDirection,
        ) std.Io.Writer.Error!void {
            try @import("../formats/mermaid.zig").write(self, writer, direction);
        }

        pub fn writeDot(self: *const Self, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            try @import("../formats/dot.zig").write(self, writer);
        }
    };
}
