//! One long-lived graph, not repeated restarts. No per-frame allocations.
const std = @import("std");
const df = @import("zigui_dataflow");
const resources = @import("resources.zig");
const Io = std.Io;
const Frame = struct { seq: u64, stamp: Io.Timestamp };
const timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };
const capacity = 32;
const Reader = struct {
    io: Io,
    count: u64 = 0,
    latency: [64]u64 = @splat(0),

    fn accept(raw: *anyopaque, token: *const df.Token, f: Frame) anyerror!void {
        const self: *Reader = @ptrCast(@alignCast(raw));
        try token.check();
        if (f.seq != self.count) return error.LostOrDuplicate;
        const ns = f.stamp.durationTo(.now(self.io, .awake)).nanoseconds;
        const us: u64 = @intCast(@max(1, @divTrunc(ns + 999, 1000)));
        self.latency[std.math.log2_int_ceil(u64, us)] += 1;
        self.count += 1;
    }
    fn p99(self: *const Reader) u64 {
        var sum: u64 = 0;
        for (self.latency, 0..) |freq, i| {
            sum += freq;
            if (sum >= self.count - self.count / 100) return @as(u64, 1) << @intCast(i);
        }
        unreachable;
    }
};

fn process(_: *anyopaque, token: *const df.Token, frame: Frame) !Frame {
    try token.check();
    return frame;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 2) return error.ExpectedSeconds;
    const seconds = if (args.len == 2) try std.fmt.parseInt(u32, args[1], 10) else 1;
    if (seconds == 0) return error.ExpectedPositiveSeconds;
    const io = init.io;
    var readers: [2]Reader = @splat(.{ .io = io });
    var g = df.Graph.init(init.gpa, io);
    defer g.deinit();
    const stage = try df.TransformBlock(Frame, Frame).init(&g, .{ .capacity = capacity, .max_concurrency = 2 }, process, &readers);
    const fan = try df.ReliableBroadcastBlock(Frame).init(&g, .{ .capacity = capacity });
    _ = try stage.output.linkTo(&fan.input, .{ .propagate_completion = true });
    var nodes: [6]*df.Node = undefined;
    nodes[0] = &stage.node;
    nodes[1] = &fan.node;
    for (&readers, 0..) |*reader, index| {
        const writer = try df.ActionBlock(Frame).init(&g, .{ .capacity = capacity }, Reader.accept, reader);
        const sub = try fan.subscribeTo(&writer.input);
        nodes[2 + index * 2] = &sub.node;
        nodes[3 + index * 2] = &writer.node;
    }
    const start = Io.Timestamp.now(io, .awake);
    var sent: u64 = 0;
    var next_sample: i96 = 0;
    var baseline: ?resources.Sample = null;
    while (true) {
        const now = Io.Timestamp.now(io, .awake);
        const elapsed = @divTrunc(start.durationTo(now).nanoseconds, std.time.ns_per_s);
        if (elapsed >= next_sample or elapsed >= seconds) {
            if (try resources.sample()) |s| {
                std.debug.print("elapsed_s={d} sent={d} rss_bytes={d} threads={d}\n", .{ elapsed, sent, s.rss, s.threads });
                if (baseline) |base| {
                    if (s.rss > base.rss + 32 * 1024 * 1024 or s.threads > base.threads + 2) return error.ResourceGrowth;
                } else if (sent > 0) baseline = s;
            }
            next_sample = elapsed + 10;
        }
        if (elapsed >= seconds) break;
        try stage.input.sendTimeout(io, .{ .seq = sent, .stamp = now }, timeout);
        sent += 1;
    }
    stage.input.complete();
    const deadline = timeout.toDeadline(io);
    var peak: usize = 0;
    for (nodes) |node| {
        try node.completion.waitTimeout(io, deadline);
        const m = node.metrics();
        peak = @max(peak, m.peak_queued);
        if (m.accepted != sent or m.queued != 0 or m.running != 0 or m.errors != 0 or m.dropped != 0 or peak > capacity) return error.Unbalanced;
    }
    for (&readers) |*r| if (r.count != sent or sent == 0) return error.WrongCount;
    const ms = @divTrunc(start.durationTo(.now(io, .awake)).nanoseconds, std.time.ns_per_ms);
    std.debug.print("elapsed_ms={d} per_sink={d} fps={d} p99_us_upper={d}/{d} peak_queue={d} errors=0 drops=0\n", .{
        ms, sent, @divTrunc(@as(i128, sent) * 1000, ms), readers[0].p99(), readers[1].p99(), peak,
    });
}
