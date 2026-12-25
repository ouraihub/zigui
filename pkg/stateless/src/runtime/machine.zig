const std = @import("std");
const api = @import("../model/types.zig");
const codec = @import("../formats/snapshot.zig");
const Result = api.FireResult;
const Io = std.Io;
const QueryError = api.QueryError;
const CallbackError = api.CallbackError;
const ListError = QueryError || error{BufferTooSmall};
const resolution = @import("resolution.zig");

fn checkEnum(comptime T: type) void {
    if (@typeInfo(T) != .@"enum" or @typeInfo(T).@"enum".mode != .exhaustive or
        @typeInfo(T).@"enum".field_names.len == 0)
        @compileError("expected a non-empty exhaustive enum");
}

pub fn StateMachine(
    comptime S: type,
    comptime Event: type,
    comptime Context: type,
    comptime options: api.Options,
) type {
    const immediate = options.firing_mode == .immediate;
    const capacity = if (immediate) 0 else options.queue_capacity;
    const tagged = @typeInfo(Event) == .@"union";
    const T = if (tagged) std.meta.Tag(Event) else Event;
    checkEnum(S);
    checkEnum(T);
    if (options.max_guard_failures == 0) @compileError("max_guard_failures must be positive");
    return struct {
        const Self = @This();
        pub const State = S;
        pub const Input = Event;
        const Execution = @import("execution.zig").Execution(Self, immediate);
        const Queries = @import("queries.zig").Queries(Self);
        pub const Trigger = T;
        pub const ConfigError = api.ConfigError;
        pub const Definition = @import("../model/definition.zig").Definition(Self, options);
        pub const Transition = struct {
            from: S,
            to: S,
            event: *const Event,

            pub fn isReentry(self: @This()) bool {
                return self.from == self.to;
            }
        };
        pub const GuardClause = @import("../model/descriptors.zig").GuardClause(Self);
        pub const PossibleDestination = struct { state: S, criterion: []const u8 = "" };
        pub const Info = @import("../model/info.zig").Info(Self);
        pub const Guard = *const fn (*const Context, *const Event) bool;
        pub const Selector = *const fn (*const Context, *const Event) S;
        pub const Action = *const fn (*Context, *const Transition) void;
        pub const Observer = *const fn (*Context, *const Event, Result) void;
        pub const Accessors = struct {
            get: *const fn (*const Context) S,
            set: *const fn (*Context, S) void,
        };
        pub const LifecycleAction = *const fn (*Context) void;
        pub const Task = Io.Future(CallbackError!void);
        pub const GuardTask = Io.Future(CallbackError!bool);
        pub const SelectorTask = Io.Future(CallbackError!S);
        pub const AsyncAction = *const fn (*Context, *const Transition, Io) Task;
        pub const AsyncLifecycle = *const fn (*Context, Io) Task;
        pub const AsyncObserver = *const fn (*Context, *const Event, Result, Io) Task;
        pub const AsyncGuard = *const fn (*const Context, *const Event, Io) GuardTask;
        pub const AsyncSelector = *const fn (*const Context, *const Event, Io) SelectorTask;
        pub const Condition = union(enum) { sync: Guard, task: AsyncGuard };
        pub const Destination = union(enum) { sync: Selector, task: AsyncSelector };
        pub const Operation = union(enum) { sync: Action, task: AsyncAction };
        pub const Lifecycle = union(enum) { sync: LifecycleAction, task: AsyncLifecycle };
        pub const Diagnostics = resolution.Diagnostics(Self, options.max_guard_failures);
        pub const DetailedObserver = *const fn (*Context, *const Event, *const Diagnostics) void;
        pub const AsyncDetailedObserver = *const fn (
            *Context,
            *const Event,
            *const Diagnostics,
            Io,
        ) Task;
        pub const Unhandled = union(enum) {
            sync: Observer,
            task: AsyncObserver,
            detailed: DetailedObserver,
            detailed_task: AsyncDetailedObserver,
        };
        const registry = @import("../model/callbacks.zig");
        pub const Callbacks = registry.Callbacks(Self, options.max_callbacks);
        pub const SyncCall = @import("sync_call.zig").SyncCall(Self);

        definition: *const Definition,
        context: *Context,
        storage: union(enum) { local: S, external: *S, accessors: Accessors },
        callbacks: Callbacks,
        last_rejection: ?Diagnostics = null,
        sync_call: ?*SyncCall = null,
        firing: bool = false,
        in_lifecycle: bool = false,
        pending: @import("queue.zig").Queue(Event, capacity) = .{},

        pub fn define(
            comptime initial: S,
            comptime configure: fn (*Definition) ConfigError!void,
        ) Definition {
            return comptime blk: {
                @setEvalBranchQuota(100_000);
                var d = Definition.init(initial);
                configure(&d) catch |err| @compileError("stateless: " ++ @errorName(err));
                d.seal() catch |err| @compileError("stateless: " ++ @errorName(err));
                break :blk d;
            };
        }

        pub fn init(d: *const Definition, context: *Context) error{NotSealed}!Self {
            if (!d.sealed) return error.NotSealed;
            return .{
                .definition = d,
                .context = context,
                .storage = .{ .local = d.initial },
                .callbacks = d.callbacks,
            };
        }

        /// Borrow an existing business object's state without overwriting it on attachment.
        pub fn initExternal(d: *const Definition, ctx: *Context, slot: *S) error{NotSealed}!Self {
            var machine = try init(d, ctx);
            machine.storage = .{ .external = slot };
            return machine;
        }

        pub fn initWithAccessors(
            d: *const Definition,
            ctx: *Context,
            accessors: Accessors,
        ) error{NotSealed}!Self {
            var machine = try init(d, ctx);
            machine.storage = .{ .accessors = accessors };
            return machine;
        }

        pub fn getInfo(self: *const Self) Info {
            return self.definition.getInfo();
        }

        pub fn state(self: *const Self) S {
            return switch (self.storage) {
                .local => |s| s,
                .external => |slot| slot.*,
                .accessors => |a| a.get(self.context),
            };
        }

        pub fn setState(self: *Self, value: S) void {
            switch (self.storage) {
                .local => |*s| s.* = value,
                .external => |slot| slot.* = value,
                .accessors => |a| a.set(self.context, value),
            }
        }

        pub fn isInState(self: *const Self, target: S) bool {
            var cursor: ?S = self.state();
            while (cursor) |s| : (cursor = self.definition.node(s).parent) {
                if (s == target) return true;
            }
            return false;
        }

        pub fn tag(event: *const Event) T {
            return if (tagged) std.meta.activeTag(event.*) else event.*;
        }

        pub fn canFireDetailed(
            self: *const Self,
            event: Event,
            report: *Diagnostics,
        ) QueryError!bool {
            return self.explain(event, report, null);
        }

        pub fn canFireDetailedAsync(
            self: *const Self,
            io: Io,
            event: Event,
            report: *Diagnostics,
        ) Io.Future(QueryError!bool) {
            return io.async(explain, .{ self, event, report, io });
        }

        fn explain(self: *const Self, event: Event, report: *Diagnostics, io: ?Io) QueryError!bool {
            return try resolution.resolve(Self, self, self.state(), &event, io, report) == .matched;
        }

        pub fn lastRejection(self: *const Self) ?*const Diagnostics {
            return if (self.last_rejection) |*r| r else null;
        }

        pub fn canFire(self: *const Self, event: Event) QueryError!bool {
            return self.check(event, null);
        }

        fn check(self: *const Self, event: Event, io: ?Io) QueryError!bool {
            return try resolution.resolve(Self, self, self.state(), &event, io, null) == .matched;
        }

        pub fn canFireAsync(self: *const Self, io: Io, event: Event) Io.Future(QueryError!bool) {
            return io.async(check, .{ self, event, io });
        }

        pub fn canFireTag(self: *const Self, trigger: T) QueryError!bool {
            return self.canFire(Queries.event(trigger));
        }

        pub fn permittedTriggers(self: *const Self, buf: []T) ListError![]T {
            return Queries.tags(self, buf, null);
        }

        pub fn getDetailedPermittedTriggers(
            self: *const Self,
            io: Io,
            buf: []Info.TriggerInfo,
        ) Io.Future(ListError![]Info.TriggerInfo) {
            return io.async(Queries.details, .{ self, buf, io });
        }

        pub fn writeDescription(
            self: *const Self,
            io: Io,
            w: *Io.Writer,
        ) (ListError || Io.Writer.Error)!void {
            var buf: [std.enums.EnumIndexer(T).count]T = undefined;
            const tags = try Queries.tags(self, &buf, io);
            try w.print("StateMachine {{ State = {s}, PermittedTriggers = {{ ", .{
                @tagName(self.state()),
            });
            for (tags, 0..) |trigger, i| {
                if (i != 0) try w.writeAll(", ");
                try w.writeAll(@tagName(trigger));
            }
            try w.writeAll(" }}");
        }

        pub fn permittedEvents(
            self: *const Self,
            candidates: []const Event,
            buf: []Event,
        ) ListError![]Event {
            return self.filter(candidates, buf, null);
        }

        pub fn permittedEventsAsync(
            self: *const Self,
            io: Io,
            candidates: []const Event,
            buf: []Event,
        ) Io.Future(ListError![]Event) {
            return io.async(filter, .{ self, candidates, buf, io });
        }

        pub fn permittedTriggersAsync(
            self: *const Self,
            io: Io,
            buf: []T,
        ) Io.Future(ListError![]T) {
            return io.async(Queries.tags, .{ self, buf, io });
        }

        fn filter(
            self: *const Self,
            candidates: []const Event,
            buf: []Event,
            io: ?Io,
        ) ListError![]Event {
            var len: usize = 0;
            const source = self.state();
            for (candidates) |*event| {
                if (try resolution.resolve(Self, self, source, event, io, null) != .matched)
                    continue;
                if (len == buf.len) return error.BufferTooSmall;
                buf[len] = event.*;
                len += 1;
            }
            return buf[0..len];
        }

        pub fn activate(self: *Self) api.FireError!void {
            return self.lifecycle(true, null);
        }

        pub fn deactivate(self: *Self) api.FireError!void {
            return self.lifecycle(false, null);
        }

        pub fn activateAsync(self: *Self, io: Io) Io.Future(api.FireError!void) {
            return io.async(lifecycle, .{ self, true, io });
        }

        pub fn deactivateAsync(self: *Self, io: Io) Io.Future(api.FireError!void) {
            return io.async(lifecycle, .{ self, false, io });
        }

        fn lifecycle(self: *Self, starting: bool, io: ?Io) api.FireError!void {
            const exec: Execution = .{ .machine = self, .io = io };
            try exec.lifecycle(starting);
        }

        pub fn fire(self: *Self, event: Event) api.FireError!Result {
            return self.dispatch(event, options.strict, null);
        }

        /// Borrow the machine, event payloads and context exclusively until await.
        pub fn fireAsync(self: *Self, io: Io, event: Event) Io.Future(api.FireError!Result) {
            return io.async(dispatch, .{ self, event, options.strict, io });
        }

        pub fn tryFire(self: *Self, event: Event) api.FireError!Result {
            return self.dispatch(event, false, null);
        }

        pub fn tryFireAsync(self: *Self, io: Io, event: Event) Io.Future(api.FireError!Result) {
            return io.async(dispatch, .{ self, event, false, io });
        }

        fn dispatch(self: *Self, event: Event, strict: bool, io: ?Io) api.FireError!Result {
            if (self.firing) {
                if (immediate) return self.one(&event, strict, io);
                if (capacity == 0) return error.Reentrant;
                try self.pending.push(event, strict);
                return .queued;
            }
            self.firing = true;
            defer self.firing = false;
            if (capacity == 0) return self.one(&event, strict, io);
            errdefer self.pending.len = 0;
            const result = try self.one(&event, strict, io);
            while (self.pending.pop()) |item| _ = try self.one(&item.event, item.strict, io);
            return result;
        }

        fn one(self: *Self, event: *const Event, strict: bool, io: ?Io) api.FireError!Result {
            const source = self.state();
            const exec: Execution = .{ .machine = self, .io = io };
            self.last_rejection = null;
            var report: Diagnostics = undefined;
            const selected = try resolution.resolve(Self, self, source, event, io, &report);
            const result = switch (selected) {
                .matched => |i| try exec.apply(source, i, event),
                .absent => Result.not_permitted,
                .rejected => Result.guard_rejected,
            };
            if (selected != .matched) self.last_rejection = report;
            if (self.definition.result) |observer| observer(self.context, event, result);
            if (result == .not_permitted or result == .guard_rejected) {
                if (self.definition.unhandled) |callback| {
                    switch (callback) {
                        .sync => |run| run(self.context, event, result),
                        .detailed => |run| run(self.context, event, &report),
                        .detailed_task => |run| {
                            const scheduler = io orelse return error.AsyncRequired;
                            var task = run(self.context, event, &report, scheduler);
                            try task.await(scheduler);
                        },
                        .task => |run| {
                            const scheduler = io orelse return error.AsyncRequired;
                            var task = run(self.context, event, result, scheduler);
                            try task.await(scheduler);
                        },
                    }
                } else if (strict) {
                    if (result == .not_permitted) return error.UnhandledTrigger;
                    return error.GuardRejected;
                }
            }
            return result;
        }

        pub fn beforeAwait(self: *Self, active: bool) void {
            if (active) if (self.sync_call) |call| call.suspendOnce();
        }

        pub fn invoke(
            self: *Self,
            op: Operation,
            change: *const Transition,
            io: ?Io,
        ) api.FireError!void {
            switch (op) {
                .sync => |run| run(self.context, change),
                .task => |run| {
                    const scheduler = io orelse return error.AsyncRequired;
                    var task = run(self.context, change, scheduler);
                    self.beforeAwait(task.any_future != null);
                    try task.await(scheduler);
                },
            }
        }

        pub fn snapshot(self: *const Self, buf: []u8) error{BufferTooSmall}![]u8 {
            return codec.encode(self.state(), options.snapshot_version, buf);
        }

        pub fn restore(
            self: *Self,
            bytes: []const u8,
        ) error{ Reentrant, InvalidSnapshot, VersionMismatch, UnknownState }!void {
            if (self.firing or self.in_lifecycle) return error.Reentrant;
            self.setState(try codec.decode(S, options.snapshot_version, bytes));
        }
    };
}
