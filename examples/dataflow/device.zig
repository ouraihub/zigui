//! A bounded sensor pipeline: ordered calibration, FIFO frame pairing, and batch output.
const std = @import("std");
const df = @import("zigui_dataflow");

const RawFrame = struct { id: u64, value: f64 };
const Reference = struct { id: u64, offset: f64 };
const Calibrated = struct { id: u64, value: f64 };
const Pair = @Tuple(&.{ Calibrated, Reference });
const Metric = struct { first_id: u64, last_id: u64, count: usize, error_sum: f64 };

const Calibration = struct { gain: f64, bias: f64 };
const SinkState = struct {
    preview: *df.BroadcastBlock(Calibrated),
    metrics: *df.BufferBlock(Metric),
};

fn calibrate(ctx: *anyopaque, _: *const df.Token, frame: RawFrame) anyerror!Calibrated {
    const calibration: *Calibration = @ptrCast(@alignCast(ctx));
    return .{ .id = frame.id, .value = frame.value * calibration.gain + calibration.bias };
}

fn makeWriter(comptime Batch: type) *const fn (
    *anyopaque,
    *const df.Token,
    Batch,
) anyerror!void {
    return struct {
        fn write(ctx: *anyopaque, _: *const df.Token, batch: Batch) anyerror!void {
            const state: *SinkState = @ptrCast(@alignCast(ctx));
            var metric: Metric = .{ .first_id = 0, .last_id = 0, .count = 0, .error_sum = 0 };
            for (batch.slice(), 0..) |pair, index| {
                if (pair[0].id != pair[1].id) return error.FrameMismatch;
                if (index == 0) metric.first_id = pair[0].id;
                metric.last_id = pair[0].id;
                metric.count += 1;
                metric.error_sum += pair[0].value - pair[1].offset;
                try state.preview.input.post(pair[0]);
            }
            try state.metrics.input.post(metric);
        }
    }.write;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var graph = df.Graph.init(init.gpa, io);
    defer graph.deinit();

    var calibration: Calibration = .{ .gain = 1.02, .bias = -0.5 };
    const source = try df.BufferBlock(RawFrame).init(&graph, .{ .capacity = 4 });
    const references = try df.BufferBlock(Reference).init(&graph, .{ .capacity = 8 });
    const calibrated = try df.TransformBlock(RawFrame, Calibrated).init(
        &graph,
        .{ .capacity = 8, .max_concurrency = 3, .ensure_ordered = true },
        calibrate,
        &calibration,
    );
    const joined = try df.JoinBlock(Calibrated, Reference).init(&graph, .{ .capacity = 8 });
    const batches = try df.BatchBlock(Pair, 4).init(&graph, .{});
    const Batch = df.BatchBlock(Pair, 4).Output;
    const preview = try df.BroadcastBlock(Calibrated).init(&graph, .{});
    const metrics = try df.BufferBlock(Metric).init(&graph, .{ .capacity = 8 });
    var sink_state: SinkState = .{ .preview = preview, .metrics = metrics };
    const writer = try df.ActionBlock(Batch).init(
        &graph,
        .{ .capacity = 4 },
        makeWriter(Batch),
        &sink_state,
    );

    _ = try source.output.linkTo(&calibrated.input, .{ .propagate_completion = true });
    _ = try calibrated.output.linkTo(&joined.inputs[0], .{ .propagate_completion = true });
    _ = try references.output.linkTo(&joined.inputs[1], .{ .propagate_completion = true });
    _ = try joined.output.linkTo(&batches.input, .{ .propagate_completion = true });
    _ = try batches.output.linkTo(&writer.input, .{ .propagate_completion = true });

    for (0..12) |i| {
        const id: u64 = @intCast(i);
        try source.input.send(io, .{ .id = id, .value = @floatFromInt(20 + i) });
        try references.input.send(io, .{ .id = id, .offset = @floatFromInt(20 + i) });
    }
    source.input.complete();
    references.input.complete();
    try writer.node.completion.wait(io);

    if (preview.output.tryReceive()) |latest| {
        std.debug.print("latest preview frame={d} value={d:.2}\n", .{ latest.id, latest.value });
    }
    while (metrics.output.tryReceive()) |metric| {
        std.debug.print("batch frames {d}..{d}, count={d}, error={d:.3}\n", .{
            metric.first_id, metric.last_id, metric.count, metric.error_sum,
        });
    }
}
