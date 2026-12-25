//! A feedback edge crosses a serial worker, never Graph.pump's synchronous routes.
const std = @import("std");
const c = @import("../contracts/types.zig");
const Target = @import("target.zig").Target;
const ActionBlock = @import("../blocks/action.zig").ActionBlock;

pub fn Feedback(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Options = struct {
            max_iterations: usize,
            capacity: usize = 1,
            timeout: std.Io.Clock.Duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
        };
        /// Return null to close the loop, or the next value to send upstream.
        pub const Step = *const fn (*anyopaque, *const c.Token, T) anyerror!?T;

        destination: *Target(T),
        step: Step,
        context: *anyopaque,
        remaining: usize,
        timeout: std.Io.Timeout,

        /// The graph owns the return edge. Link the last stage to the returned sink.
        pub fn init(destination: *Target(T), opts: Options, step: Step, context: *anyopaque) c.InitError!*ActionBlock(T) {
            if (opts.max_iterations == 0 or opts.timeout.raw.nanoseconds <= 0) return error.InvalidOptions;
            const g = destination.node.graph;
            const self = try g.allocator.create(Self);
            errdefer g.allocator.destroy(self);
            self.* = .{
                .destination = destination,
                .step = step,
                .context = context,
                .remaining = opts.max_iterations,
                .timeout = .{ .duration = opts.timeout },
            };
            return ActionBlock(T).initWithHooks(g, .{ .capacity = opts.capacity }, run, self, .{ .fault = abortLoop, .close = release });
        }

        fn run(ctx: *anyopaque, token: *const c.Token, item: T) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            try token.check();
            if (self.remaining == 0) return error.IterationLimit;
            self.remaining -= 1;
            const value = try self.step(self.context, token, item) orelse {
                self.destination.complete();
                return;
            };
            if (self.remaining == 0) return error.IterationLimit;
            try self.destination.sendWithToken(token, value, self.timeout);
        }

        fn abortLoop(ctx: *anyopaque, err: anyerror) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.destination.node.fault(err);
        }

        fn release(ctx: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.destination.node.graph.allocator.destroy(self);
        }
    };
}
