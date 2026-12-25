const std = @import("std");
const t = std.testing;
const df = @import("zigui_dataflow");
const io = t.io;
const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };
const Two = df.JoinBlock(u32, u32);
const Three = df.JoinBlock3(u32, u32, u32);
const Buffer = df.BufferBlock(u32);

fn construct(comptime J: type) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for ([_]bool{ true, false }) |greedy| {
        const j = try J.init(&g, .{ .greedy = greedy, .capacity = 1 });
        inline for (&j.inputs) |*input| {
            if (greedy) try input.post(11) else try t.expectError(error.Full, input.post(11));
        }
        try t.expect((j.output.tryReceive() != null) == greedy);
    }
}
test "JoinBlockTests.TestCtor2" {
    try construct(Two);
}
test "JoinBlockTests.TestCtor3" {
    try construct(Three);
}
// DIFF: Invalid capacity and group count replace unrepresentable null options and headers.
test "JoinBlockTests.TestArgumentExceptions" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    inline for (.{ Two, Three }) |J| {
        try t.expectError(error.InvalidOptions, J.init(&g, .{ .capacity = 0 }));
        try t.expectError(error.InvalidOptions, J.init(&g, .{ .max_groups = 0 }));
    }
}
fn checkPair(j: anytype, i: u32) !void {
    const tuple = j.output.tryReceive().?;
    inline for (tuple, 0..) |v, k| try t.expectEqual(i + k, v);
}
test "JoinBlockTests.TestPostThenReceive" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    inline for (.{ Two, Three }) |J| {
        const j = try J.init(&g, .{});
        for (0..10) |i| {
            inline for (&j.inputs, 0..) |*input, k| try input.post(@intCast(i + k));
            try checkPair(j, @intCast(i));
        }
    }
}
test "JoinBlockTests.TestPostAllThenReceive" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    inline for (.{ Two, Three }) |J| {
        const j = try J.init(&g, .{});
        inline for (&j.inputs, 0..) |*input, k| {
            for (0..2) |i| try input.post(@intCast(i + k));
        }
        for (0..2) |i| try checkPair(j, @intCast(i));
    }
}
test "JoinBlockTests.TestSendAllThenReceive" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    inline for (.{ Two, Three }) |J| {
        for ([_]bool{ true, false }) |greedy| {
            const j = try J.init(&g, .{ .greedy = greedy });
            for (0..2) |i| {
                var tasks: [j.inputs.len]std.Io.Future((df.SendError || error{Timeout})!void) = undefined;
                var started: usize = 0;
                defer for (tasks[0..started]) |*task| {
                    task.cancel(io) catch {};
                };
                inline for (&j.inputs, 0..) |*input, k| {
                    tasks[k] = try io.concurrent(df.Target(u32).sendTimeout, .{ input, io, @as(u32, @intCast(i + k)), limit });
                    started += 1;
                }
                for (&tasks) |*task| try task.await(io);
            }
            for (0..2) |i| try checkPair(j, @intCast(i));
        }
    }
}
test "JoinBlockTests.TestOneTargetInsufficient" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    inline for (.{ Two, Three }) |J| {
        const j = try J.init(&g, .{});
        try j.inputs[0].post(1);
        try t.expect(j.output.tryReceive() == null);
        j.inputs[1].complete();
        try j.node.completion.waitTimeout(io, limit);
        try t.expect(j.output.tryReceive() == null);
    }
}
fn canceled(comptime J: type) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const j = try J.init(&g, .{ .max_groups = 1, .initially_canceled = true });
    inline for (&j.inputs) |*port| {
        try t.expectError(error.Closed, port.post(42));
        try t.expectError(error.Closed, port.sendTimeout(io, 43, limit));
    }
    try t.expect(j.output.tryReceive() == null);
    j.node.complete();
    try t.expectError(error.Canceled, j.node.completion.waitTimeout(io, limit));
}
test "JoinBlockTests.TestPrecancellation2" {
    try canceled(Two);
}
test "JoinBlockTests.TestPrecancellation3" {
    try canceled(Three);
}

test "JoinBlockTests.TestCompletionThroughTargets" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    inline for (.{ Two, Three }) |J| {
        const j = try J.init(&g, .{});
        try j.inputs[0].post(1);
        j.inputs[0].complete();
        try t.expect(!j.node.completion.finished());
        j.inputs[1].complete();
        try j.node.completion.waitTimeout(io, limit);
    }
}
// DIFF: propagate upstream faults through a link instead of ITargetBlock.Fault.
test "JoinBlockTests.TestFaultThroughTargets" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    inline for (.{ Two, Three }, .{ 1, 2 }) |J, k| {
        const j = try J.init(&g, .{});
        const src = try Buffer.init(&g, .{});
        _ = try src.output.linkTo(&j.inputs[k], .{ .propagate_completion = true });
        src.node.fault(error.Format);
        try t.expectError(error.Faulted, j.node.completion.waitTimeout(io, limit));
        try t.expectEqual(error.Format, j.node.completion.cause().?);
    }
}
// DIFF: input ports share the node's completion rather than throwing NotSupportedException.
test "JoinBlockTests.TestCompletionTask" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    inline for (.{ Two, Three }) |J| {
        const j = try J.init(&g, .{});
        const done = &j.inputs[0].node.completion;
        try t.expect(!done.finished());
        j.node.complete();
        try done.waitTimeout(io, limit);
        try t.expectEqual(df.Status.completed, j.node.completion.status());
    }
}
test "JoinBlockTests.TestCompletionThroughBlock" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    inline for (.{ Two, Three }) |J| {
        const j = try J.init(&g, .{});
        try j.inputs[0].post(2);
        j.node.complete();
        try j.node.completion.waitTimeout(io, limit);
        try t.expect(j.output.tryReceive() == null);
    }
}
test "JoinBlockTests.TestNonGreedyDropPostponedOnCompletion" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const j = try Two.init(&g, .{ .greedy = false });
    const b = try Buffer.init(&g, .{});
    try b.input.post(1);
    _ = try b.output.linkTo(&j.inputs[0], .{});
    j.node.complete();
    try j.node.completion.waitTimeout(io, limit);
    try t.expectEqual(1, b.output.tryReceive().?);
}
test "JoinBlockTests.TestNonGreedyPostponedMessagesNotAvailable" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const j = try Two.init(&g, .{ .greedy = false });
    var tasks: [3]std.Io.Future(df.SendError!void) = undefined;
    var n: usize = 0;
    defer for (tasks[0..n]) |*task| {
        task.cancel(io) catch {};
    };
    for (&tasks, 0..) |*task, i| {
        task.* = try io.concurrent(df.Target(u32).send, .{ &j.inputs[0], io, @as(u32, @intCast(i)) });
        n += 1;
    }
    for (&tasks) |*task| try t.expectError(error.Canceled, task.cancel(io));
    try t.expectError(error.Full, j.inputs[1].post(1));
    j.inputs[1].complete();
    j.inputs[0].complete();
    try j.node.completion.waitTimeout(io, limit);
    try t.expect(j.output.tryReceive() == null);
}
test "JoinBlockTests.TestMaxNumberOfGroups" {
    for ([_]bool{ true, false }) |greedy| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const j = try Two.init(&g, .{ .greedy = greedy, .capacity = 2, .max_groups = 2 });
        const sink = try df.BufferBlock(Two.Output).init(&g, .{});
        _ = try j.output.linkTo(&sink.input, .{ .propagate_completion = true });
        inline for (&j.inputs, 0..) |*input, k| {
            const src = try Buffer.init(&g, .{});
            for (0..10) |i| try src.input.post(@intCast(i + k));
            _ = try src.output.linkTo(input, .{});
        }
        try j.node.completion.waitTimeout(io, limit);
        for (0..2) |i| try checkPair(sink, @intCast(i));
        try sink.node.completion.waitTimeout(io, limit);
        inline for (&j.inputs) |*input| try t.expectError(error.Closed, input.post(3));
    }
}
const Branch = df.JoinBlock(Two.Output, Two.Output);
const Tree = df.JoinBlock(Branch.Output, Branch.Output);
fn reject(_: Two.Output) bool {
    return false;
}
fn accept(_: Two.Output) bool {
    return true;
}
// DIFF: identical seven-node structure, unsigned leaves instead of boxed CLR objects. No per-task quota.
test "JoinBlockTests.TestTree" {
    for ([_]bool{ true, false }) |greedy| for ([_]usize{ 1, 16 }) |cap| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const options: df.Options = .{ .greedy = greedy, .capacity = cap };
        const top = try Tree.init(&g, options);
        const sink = try df.BufferBlock(Tree.Output).init(&g, .{});
        _ = try top.output.linkTo(&sink.input, .{ .propagate_completion = true });
        const drop = try df.NullTarget(Two.Output).init(&g);
        inline for (&top.inputs) |*root_input| {
            const branch = try Branch.init(&g, options);
            _ = try branch.output.linkTo(root_input, .{ .propagate_completion = true });
            inline for (&branch.inputs, 0..) |*input, k| {
                const leaf = try Two.init(&g, options);
                _ = try leaf.output.linkTo(&drop.input, .{ .filter = reject });
                _ = try leaf.output.linkTo(input, .{ .filter = if (k == 0) accept else null, .propagate_completion = true });
                inline for (&leaf.inputs) |*port| {
                    const b = try Buffer.init(&g, .{});
                    for (0..5) |i| try b.input.post(@intCast(i));
                    b.node.complete();
                    _ = try b.output.linkTo(port, .{ .propagate_completion = true });
                }
            }
        }
        for (0..5) |i| {
            const item = sink.output.tryReceive() orelse return error.LostTuple;
            inline for (item) |half| {
                inline for (half) |pair| {
                    inline for (pair) |v| try t.expectEqual(i, v);
                }
            }
        }
        try sink.node.completion.waitTimeout(io, limit);
        try t.expectEqual(0, drop.node.metrics().dropped);
    };
}
