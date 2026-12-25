const std = @import("std");
const testing = std.testing;
const df = @import("zigui_dataflow");

const RawFrame = struct { id: u64, value: f64 };
const Calibrated = struct { id: u64, value: f64 };

fn waitFor(event: *std.Io.Event) !void {
    try event.waitTimeout(testing.io, .{
        .duration = .{ .raw = .fromMilliseconds(5000), .clock = .awake },
    });
}

test "bounded calibrated pipeline preserves every frame in order" {
    const Count = 32;
    const State = struct {
        values: [Count]Calibrated = undefined,
        count: std.atomic.Value(usize) = .init(0),
        done: std.Io.Event = .unset,
        fn calibrate(_: *anyopaque, _: *const df.Token, frame: RawFrame) anyerror!Calibrated {
            return .{ .id = frame.id, .value = frame.value * 1.25 - 3 };
        }
        fn collect(ctx: *anyopaque, _: *const df.Token, value: Calibrated) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const index = self.count.fetchAdd(1, .seq_cst);
            self.values[index] = value;
            if (index + 1 == Count) self.done.set(testing.io);
        }
    };

    var state: State = .{};
    var graph = df.Graph.init(testing.allocator, testing.io);
    defer graph.deinit();
    const source = try df.BufferBlock(RawFrame).init(&graph, .{ .capacity = 2 });
    const transform = try df.TransformBlock(RawFrame, Calibrated).init(
        &graph,
        .{ .capacity = 2, .max_concurrency = 4, .ensure_ordered = true },
        State.calibrate,
        &state,
    );
    const sink = try df.ActionBlock(Calibrated).init(
        &graph,
        .{ .capacity = 2 },
        State.collect,
        &state,
    );
    _ = try source.output.linkTo(&transform.input, .{ .propagate_completion = true });
    _ = try transform.output.linkTo(&sink.input, .{ .propagate_completion = true });

    for (0..Count) |i| {
        try source.input.send(testing.io, .{
            .id = @intCast(i),
            .value = @floatFromInt(i),
        });
    }
    try waitFor(&state.done);
    source.input.complete();
    try sink.node.completion.wait(testing.io);

    try testing.expectEqual(@as(usize, Count), state.count.load(.seq_cst));
    for (state.values, 0..) |value, i| {
        try testing.expectEqual(@as(u64, @intCast(i)), value.id);
        try testing.expectEqual(@as(f64, @floatFromInt(i)) * 1.25 - 3, value.value);
    }
}

test "join batches ordered frames and records preview metrics" {
    const Reference = struct { id: u64, offset: f64 };
    const Pair = @Tuple(&.{ Calibrated, Reference });
    const Metric = struct { first_id: u64, last_id: u64, count: usize };
    const Count = 16;
    const State = struct {
        values: [Count]Calibrated = undefined,
        value_count: usize = 0,
        batch_count: usize = 0,
        done: std.Io.Event = .unset,
        preview: *df.BroadcastBlock(Calibrated),
        metrics: *df.BufferBlock(Metric),
        fn calibrate(_: *anyopaque, _: *const df.Token, frame: RawFrame) anyerror!Calibrated {
            return .{ .id = frame.id, .value = frame.value * 1.25 - 3 };
        }
        fn write(
            ctx: *anyopaque,
            _: *const df.Token,
            batch: df.BatchBlock(Pair, 4).Output,
        ) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            var metric: Metric = .{ .first_id = 0, .last_id = 0, .count = 0 };
            for (batch.slice(), 0..) |pair, index| {
                if (pair[0].id != pair[1].id) return error.FrameMismatch;
                if (index == 0) metric.first_id = pair[0].id;
                metric.last_id = pair[0].id;
                metric.count += 1;
                self.values[self.value_count] = pair[0];
                self.value_count += 1;
                try self.preview.input.post(pair[0]);
            }
            try self.metrics.input.post(metric);
            self.batch_count += 1;
            if (self.batch_count == Count / 4) self.done.set(testing.io);
        }
    };

    var graph = df.Graph.init(testing.allocator, testing.io);
    defer graph.deinit();
    var state: State = .{
        .preview = try df.BroadcastBlock(Calibrated).init(&graph, .{}),
        .metrics = try df.BufferBlock(Metric).init(&graph, .{ .capacity = Count / 4 }),
    };
    const source = try df.BufferBlock(RawFrame).init(&graph, .{ .capacity = 2 });
    const refs = try df.BufferBlock(Reference).init(&graph, .{ .capacity = 2 });
    const transform = try df.TransformBlock(RawFrame, Calibrated).init(
        &graph,
        .{ .capacity = 2, .max_concurrency = 4, .ensure_ordered = true },
        State.calibrate,
        &state,
    );
    const join = try df.JoinBlock(Calibrated, Reference).init(&graph, .{ .capacity = 2 });
    const batch = try df.BatchBlock(Pair, 4).init(&graph, .{});
    const sink = try df.ActionBlock(df.BatchBlock(Pair, 4).Output).init(
        &graph,
        .{ .capacity = 2 },
        State.write,
        &state,
    );
    _ = try source.output.linkTo(&transform.input, .{ .propagate_completion = true });
    _ = try transform.output.linkTo(&join.inputs[0], .{ .propagate_completion = true });
    _ = try refs.output.linkTo(&join.inputs[1], .{ .propagate_completion = true });
    _ = try join.output.linkTo(&batch.input, .{ .propagate_completion = true });
    _ = try batch.output.linkTo(&sink.input, .{ .propagate_completion = true });

    for (0..Count) |i| {
        try source.input.send(testing.io, .{ .id = @intCast(i), .value = @floatFromInt(i) });
        try refs.input.send(testing.io, .{ .id = @intCast(i), .offset = @floatFromInt(i) });
    }
    try waitFor(&state.done);
    source.input.complete();
    refs.input.complete();
    try sink.node.completion.wait(testing.io);

    try testing.expectEqual(Count, state.value_count);
    try testing.expectEqual(Count / 4, state.batch_count);
    for (state.values, 0..) |value, i| {
        try testing.expectEqual(@as(u64, @intCast(i)), value.id);
    }
    try testing.expectEqual(@as(u64, Count - 1), state.preview.output.tryReceive().?.id);
    for (0..Count / 4) |i| {
        const metric = state.metrics.output.tryReceive().?;
        try testing.expectEqual(@as(usize, 4), metric.count);
        try testing.expectEqual(@as(u64, i * 4), metric.first_id);
        try testing.expectEqual(@as(u64, i * 4 + 3), metric.last_id);
    }
}

test "gated callback has bounded wait and is released before teardown" {
    const State = struct {
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        calls: std.atomic.Value(usize) = .init(0),
        fn run(ctx: *anyopaque, _: *const df.Token, _: u32) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.entered.set(testing.io);
            self.release.waitUncancelable(testing.io);
            _ = self.calls.fetchAdd(1, .seq_cst);
        }
    };

    var state: State = .{};
    var graph = df.Graph.init(testing.allocator, testing.io);
    defer graph.deinit();
    defer state.release.set(testing.io);
    const source = try df.BufferBlock(u32).init(&graph, .{ .capacity = 1 });
    const sink = try df.ActionBlock(u32).init(&graph, .{ .capacity = 1 }, State.run, &state);
    _ = try source.output.linkTo(&sink.input, .{ .propagate_completion = true });

    try source.input.post(7);
    try waitFor(&state.entered);
    try source.input.post(8);
    try testing.expectError(error.Full, source.input.post(9));
    state.release.set(testing.io);
    source.input.complete();
    try sink.node.completion.wait(testing.io);
    try testing.expectEqual(@as(usize, 2), state.calls.load(.seq_cst));
}
