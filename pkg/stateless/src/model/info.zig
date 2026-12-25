const std = @import("std");
const descriptors = @import("descriptors.zig");

/// Borrows the definition and its metadata. Do not mutate or destroy them during traversal.
pub fn Info(comptime Machine: type) type {
    const S = Machine.State;
    const T = Machine.Trigger;
    const Rule = descriptors.Rule(Machine);
    const Hook = descriptors.Hook(Machine);
    return struct {
        const Self = @This();
        pub const State = S;
        pub const Trigger = T;
        definition: *const Machine.Definition,

        pub fn init(d: *const Machine.Definition) Self {
            return .{ .definition = d };
        }

        pub fn initialState(self: Self) StateInfo {
            return .{ .info = self, .value = self.definition.initial };
        }

        pub fn state(self: Self, value: S) ?StateInfo {
            if (!self.definition.node(value).configured) return null;
            return .{ .info = self, .value = value };
        }

        pub fn states(self: Self) States {
            return .{ .info = self };
        }

        pub const States = struct {
            info: Self,
            parent: ?S = null,
            index: usize = 0,

            pub fn next(it: *States) ?StateInfo {
                const values = std.enums.values(S);
                while (it.index < values.len) {
                    const value = values[it.index];
                    it.index += 1;
                    const item = it.info.state(value) orelse continue;
                    if (it.parent == null or item.superstate() == it.parent) return item;
                }
                return null;
            }
        };

        pub const StateInfo = struct {
            info: Self,
            value: S,

            pub fn superstate(self: StateInfo) ?S {
                return self.info.definition.node(self.value).parent;
            }

            pub fn initialChild(self: StateInfo) ?S {
                return self.info.definition.node(self.value).initial_child;
            }

            pub fn substates(self: StateInfo) States {
                return .{ .info = self.info, .parent = self.value };
            }

            pub fn actions(self: StateInfo, phase: Phase) Actions {
                const d = self.info.definition;
                const node = d.node(self.value);
                return .{
                    .hooks = d.hooks.items(),
                    .index = switch (phase) {
                        inline else => |p| @field(node, @tagName(p)),
                    },
                };
            }

            /// Like Stateless, .all excludes ignored triggers. Order is registration order.
            pub fn transitions(self: StateInfo, filter: Filter) Transitions {
                const d = self.info.definition;
                return .{ .rules = d.rules(), .index = d.node(self.value).first, .filter = filter };
            }
        };

        pub const TriggerInfo = struct {
            value: T,

            pub fn hasParameters(self: TriggerInfo) bool {
                return self.parameterTypes().len != 0;
            }

            pub fn name(self: TriggerInfo) []const u8 {
                return @tagName(self.value);
            }

            pub fn payloadType(comptime tag: T) type {
                if (Machine.Input == T) return void;
                return @FieldType(Machine.Input, @tagName(tag));
            }

            /// Tuples describe positional parameters. Other non-void payloads are one value.
            pub fn parameterTypes(self: TriggerInfo) []const []const u8 {
                return switch (self.value) {
                    inline else => |tag| comptime parameterNames(payloadType(tag)),
                };
            }
        };

        pub const InvocationInfo = struct {
            name: ?[]const u8 = null,
            description: ?[]const u8 = null,
            is_async: bool = false,

            pub fn label(self: *const InvocationInfo) []const u8 {
                return self.description orelse self.name orelse "<null>";
            }

            fn from(item: anytype, is_async: bool) InvocationInfo {
                return .{
                    .name = item.name,
                    .description = item.description,
                    .is_async = is_async,
                };
            }
        };

        pub const Phase = enum { enter, exit, activate, deactivate };
        pub const Actions = struct {
            hooks: []const Hook,
            index: ?usize,

            pub fn next(it: *Actions) ?ActionInfo {
                const hook = &it.hooks[it.index orelse return null];
                it.index = hook.next;
                return .{ .hook = hook };
            }
        };

        pub const ActionInfo = struct {
            hook: *const Hook,

            pub fn trigger(self: ActionInfo) ?TriggerInfo {
                return .{ .value = self.hook.trigger orelse return null };
            }

            pub fn method(self: ActionInfo) InvocationInfo {
                return InvocationInfo.from(self.hook, switch (self.hook.callback) {
                    inline else => |callback| callback == .task,
                });
            }
        };

        pub const TransitionKind = std.meta.Tag(@FieldType(Rule, "effect"));
        pub const Filter = enum { all, fixed, dynamic, ignored };
        pub const Transitions = struct {
            rules: []const Rule,
            filter: Filter,
            index: ?usize,

            pub fn next(it: *Transitions) ?TransitionInfo {
                while (it.index) |i| {
                    const rule = &it.rules[i];
                    it.index = rule.next;
                    const matches = switch (it.filter) {
                        .all => rule.effect != .ignore,
                        .fixed => rule.effect != .ignore and rule.effect != .dynamic,
                        .dynamic => rule.effect == .dynamic,
                        .ignored => rule.effect == .ignore,
                    };
                    if (matches) return .{ .rule = rule };
                }
                return null;
            }
        };

        pub const GuardInfo = struct {
            condition: Machine.Condition,
            method: InvocationInfo,
        };

        pub const TransitionInfo = struct {
            rule: *const Rule,

            pub fn kind(self: TransitionInfo) TransitionKind {
                return self.rule.effect;
            }

            pub fn trigger(self: TransitionInfo) TriggerInfo {
                return .{ .value = self.rule.trigger };
            }

            pub fn destination(self: TransitionInfo) ?S {
                return switch (self.rule.effect) {
                    .external => |target| target,
                    .reentry, .internal => self.rule.from,
                    .dynamic, .ignore => null,
                };
            }

            pub fn possibleDestinations(self: TransitionInfo) []const Machine.PossibleDestination {
                return self.rule.destinations;
            }

            /// The selector or internal action, never a guard or a synthesized callback.
            pub fn method(self: TransitionInfo) ?InvocationInfo {
                return switch (self.rule.effect) {
                    inline .dynamic, .internal => |cb| InvocationInfo.from(self.rule, cb == .task),
                    else => null,
                };
            }

            pub fn guardCount(self: TransitionInfo) usize {
                return self.rule.guardCount();
            }

            pub fn guard(self: TransitionInfo, index: usize) GuardInfo {
                const clause = self.rule.guardAt(index);
                return .{
                    .condition = clause.condition,
                    .method = InvocationInfo.from(&clause, clause.condition == .task),
                };
            }
        };
    };
}

fn parameterNames(comptime Payload: type) []const []const u8 {
    if (Payload == void) return &.{};
    if (@typeInfo(Payload) == .@"struct" and @typeInfo(Payload).@"struct".is_tuple) {
        const names = @typeInfo(Payload).@"struct".field_names;
        var types: [names.len][]const u8 = undefined;
        for (names, 0..) |name, i| types[i] = @typeName(@FieldType(Payload, name));
        const result = types;
        return &result;
    }
    return &.{@typeName(Payload)};
}
