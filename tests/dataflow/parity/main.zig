const std = @import("std");
const df = @import("zigui_dataflow");
const Io = std.Io;
const Buffer = df.BufferBlock(u32);

fn post(target: anytype, value: u32) ![]const u8 {
    target.post(value) catch |err| {
        if (err == error.Full or err == error.Closed) return "declined";
        return err;
    };
    return "accepted";
}

fn drain(block: anytype, io: Io, out: *Io.Writer) !void {
    var separator: []const u8 = "";
    while (true) {
        const value = block.output.receive(io) catch |err| {
            if (err == error.Closed) break;
            return err;
        };
        try out.print("{s}{d}", .{ separator, value });
        separator = " ";
    }
    try block.node.completion.wait(io);
}

fn twice(_: *anyopaque, _: *const df.Token, value: u32) anyerror!u32 {
    return value * 2;
}

fn record(ctx: *anyopaque, _: *const df.Token, value: u32) anyerror!void {
    const out: *Io.Writer = @ptrCast(@alignCast(ctx));
    try out.print(" {d}", .{value});
}

fn expand(_: *anyopaque, _: *const df.Token, value: u32, out: *df.Emitter(u32)) anyerror!void {
    if (value == 0) return;
    try out.emit(value);
    try out.emit(value + 10);
}

fn fail(_: *anyopaque, _: *const df.Token, _: u32) anyerror!void {
    return error.BadInput;
}

fn writeBatch(out: *Io.Writer, values: []const u32) !void {
    for (values, 0..) |value, i| {
        if (i != 0) try out.writeByte(',');
        try out.print("{d}", .{value});
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var buf: [4096]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &buf);
    const out = &stdout.interface;
    var g = df.Graph.init(init.gpa, io);
    defer g.deinit();

    const fifo = try Buffer.init(&g, .{ .capacity = 2 });
    try fifo.input.post(31);
    try fifo.input.post(12);
    const full = try post(&fifo.input, 33);
    fifo.input.complete();
    try out.print("fifo full:{s} stopped:{s} drain:", .{ full, try post(&fifo.input, 44) });
    try drain(fifo, io, out);
    try out.writeByte('\n');

    for ([_]bool{ false, true }) |propagate| {
        const source = try Buffer.init(&g, .{});
        const target = try Buffer.init(&g, .{});
        if (propagate) {
            _ = try source.output.linkTo(&target.input, .{ .propagate_completion = true });
        } else {
            _ = try source.output.linkTo(&target.input, .{});
        }
        try source.input.post(5);
        source.node.complete();
        try source.node.completion.wait(io);
        const first = try target.output.receive(io);
        if (propagate) try target.node.completion.wait(io);
        const extra = try post(&target.input, 9);
        target.node.complete();
        const mode: []const u8 = if (propagate) "propagated" else "default";
        try out.print("link {s} {d} extra:{s} drain:[", .{ mode, first, extra });
        try drain(target, io, out);
        try out.writeAll("]\n");
    }

    const transform = try df.TransformBlock(u32, u32).init(&g, .{}, twice, out);
    const action = try df.ActionBlock(u32).init(&g, .{ .max_concurrency = 1 }, record, out);
    _ = try transform.output.linkTo(&action.input, .{ .propagate_completion = true });
    try out.writeAll("transform-action");
    for ([_]u32{ 7, 2, 11 }) |value| try transform.input.post(value);
    transform.node.complete();
    try transform.node.completion.wait(io);
    try action.node.completion.wait(io);
    try out.writeByte('\n');

    const many = try df.TransformManyBlock(u32, u32).init(&g, .{
        .max_concurrency = 1,
    }, expand, out);
    for ([_]u32{ 3, 0, 5 }) |value| try many.input.post(value);
    many.node.complete();
    try out.writeAll("many ");
    try drain(many, io, out);
    try out.writeByte('\n');

    const batch = try df.BatchBlock(u32, 3).init(&g, .{});
    try batch.input.post(8);
    try batch.input.post(1);
    batch.triggerBatch();
    const triggered = try batch.output.receive(io);
    for ([_]u32{ 4, 2, 3 }) |value| try batch.input.post(value);
    const whole = try batch.output.receive(io);
    try batch.input.post(6);
    batch.input.complete();
    const tail = try batch.output.receive(io);
    try batch.node.completion.wait(io);
    try out.writeAll("batch trigger:");
    try writeBatch(out, triggered.slice());
    try out.writeAll(" full:");
    try writeBatch(out, whole.slice());
    try out.writeAll(" tail:");
    try writeBatch(out, tail.slice());
    try out.writeByte('\n');

    const join = try df.JoinBlock(u32, u32).init(&g, .{});
    try join.inputs[1].post(19);
    try join.inputs[1].post(13);
    try join.inputs[0].post(2);
    try join.inputs[0].post(1);
    try out.writeAll("join");
    for (0..2) |_| {
        const pair = try join.output.receive(io);
        try out.print(" {d}:{d}", .{ pair[0], pair[1] });
    }
    join.node.complete();
    try join.node.completion.wait(io);
    try out.writeByte('\n');

    const broadcast = try df.BroadcastBlock(u32).init(&g, .{});
    const observer = try Buffer.init(&g, .{});
    _ = try broadcast.output.linkTo(&observer.input, .{});
    try broadcast.input.post(4);
    const initial = try observer.output.receive(io);
    try broadcast.input.post(17);
    const update = try observer.output.receive(io);
    const latest = try broadcast.output.receive(io);
    const again = try broadcast.output.receive(io);
    try out.print("broadcast {d} {d} latest:{d} again:{d}\n", .{ initial, update, latest, again });
    broadcast.node.complete();
    observer.node.complete();
    try broadcast.node.completion.wait(io);
    try observer.node.completion.wait(io);

    const once = try df.WriteOnceBlock(u32).init(&g, .{});
    try once.input.post(11);
    const second = try post(&once.input, 22);
    const first = try once.output.receive(io);
    const repeated = try once.output.receive(io);
    try out.print("once second:{s} first:{d} again:{d}\n", .{ second, first, repeated });
    once.node.complete();
    try once.node.completion.wait(io);

    const failed = try df.ActionBlock(u32).init(&g, .{}, fail, out);
    try failed.input.post(1);
    failed.node.completion.wait(io) catch |err| {
        if (err != error.Faulted) return err;
        try out.print("{s} {s} post:{s}\n", .{
            @tagName(failed.node.completion.status()),
            @errorName(failed.node.completion.cause() orelse return error.MissingCause),
            try post(&failed.input, 2),
        });
    };

    const canceled = try Buffer.init(&g, .{});
    try canceled.input.post(8);
    canceled.node.cancel();
    canceled.node.completion.wait(io) catch |err| {
        if (err != error.Canceled) return err;
        try out.print("{s} pending:", .{@tagName(canceled.node.completion.status())});
        if (canceled.output.tryReceive()) |item| {
            try out.print("{d}", .{item});
        } else {
            try out.writeAll("empty");
        }
        try out.print(" post:{s}\n", .{try post(&canceled.input, 9)});
    };
    const stalled = try Buffer.init(&g, .{ .capacity = 1 });
    try stalled.input.post(31);
    var stopped = try io.concurrent(df.Target(u32).send, .{ &stalled.input, io, 32 });
    if (stopped.cancel(io)) |_| return error.SendNotCanceled else |err| {
        if (err != error.Canceled) return err;
    }
    var waiting = try io.concurrent(df.Target(u32).send, .{ &stalled.input, io, 33 });
    const old = try stalled.output.receive(io);
    try waiting.await(io);
    stalled.node.complete();
    try out.print("bounded {d} ", .{old});
    try drain(stalled, io, out);
    try out.writeByte('\n');

    const delayed = try df.JoinBlock(u32, u32).init(&g, .{ .greedy = false });
    const upstream = try Buffer.init(&g, .{});
    _ = try upstream.output.linkTo(&delayed.inputs[0], .{});
    try upstream.input.post(20);
    const held = upstream.node.metrics().queued == 1 and delayed.node.metrics().accepted == 0;
    try delayed.inputs[1].send(io, 23);
    const match = try delayed.output.receive(io);
    delayed.node.complete();
    try delayed.node.completion.wait(io);
    try out.print("postponed:{s} {d}:{d}\n", .{
        if (held) "True" else "False", match[0], match[1],
    });

    const grouped = try df.BatchedJoinBlock(u32, u32, 3).init(&g, .{});
    try grouped.inputs[0].post(7);
    try grouped.inputs[0].post(8);
    try grouped.inputs[1].post(9);
    const group = try grouped.output.receive(io);
    try grouped.inputs[1].post(12);
    grouped.node.complete();
    const rest = try grouped.output.receive(io);
    try grouped.node.completion.wait(io);
    try out.writeAll("group ");
    try writeBatch(out, group[0].slice());
    try out.print(":{d} tail:{d}\n", .{ group[1].items[0], rest[1].items[0] });

    const sender = try Buffer.init(&g, .{});
    const receiver = try Buffer.init(&g, .{});
    _ = try sender.output.linkTo(&receiver.input, .{ .propagate_completion = true });
    sender.node.cancel();
    try receiver.node.completion.wait(io);
    try out.print("link canceled:{s} receiver:{s}\n", .{
        if (sender.node.completion.status() == .canceled) "True" else "False",
        if (receiver.node.completion.status() == .completed) "True" else "False",
    });

    const selection = try Buffer.init(&g, .{});
    const other = try Buffer.init(&g, .{});
    try other.input.post(22);
    const pick = try df.Source(u32).choose(io, &.{ &selection.output, &other.output });
    try out.print("choose {d}:{d}\n", .{ pick.index, pick.value });
    selection.node.complete();
    other.node.complete();
    const Handlers = struct {
        fn skip(_: *anyopaque, _: *const df.Token, v: u32) !u32 {
            if (v == 2) return error.Canceled;
            return v * 3;
        }
        fn nine(v: u32) bool {
            return v == 9;
        }
        fn ten(v: u32) bool {
            return v == 10;
        }
        fn next(_: *anyopaque, _: *const df.Token, v: u32) !u32 {
            return v + 1;
        }
        fn boolean(b: bool) []const u8 {
            return if (b) "True" else "False";
        }
    };
    const skip = try df.TransformBlock(u32, u32).init(&g, .{}, Handlers.skip, &g);
    for (1..4) |v| try skip.input.post(@intCast(v));
    skip.node.complete();
    try out.writeAll("skip-one ");
    try drain(skip, io, out);
    const read = try Buffer.init(&g, .{});
    for (9..12) |v| try read.input.post(@intCast(v));
    const ready = try read.output.outputAvailable(io, .none);
    const mismatch = read.output.tryReceiveIf(Handlers.ten) != null;
    const head = read.output.tryReceiveIf(Handlers.nine) orelse return error.NoMatch;
    var rest_buf: [3]u32 = undefined;
    const remaining = read.output.tryReceiveAll(&rest_buf);
    read.node.complete();
    try out.print("\npeek {s} mismatch:{s} first:{d} rest:", .{ Handlers.boolean(ready), Handlers.boolean(mismatch), head });
    try writeBatch(out, remaining);
    try out.print(" end:{s}\n", .{Handlers.boolean(try read.output.outputAvailable(io, .none))});
    const named = try Buffer.init(&g, .{ .name_format = "reader-{1}" });
    var label: [64]u8 = undefined;
    var expected: [64]u8 = undefined;
    const name_ok = std.mem.eql(u8, try named.node.describe(&label), try std.fmt.bufPrint(&expected, "reader-{d}", .{named.node.id}));
    try out.print("named {s}\n", .{Handlers.boolean(name_ok)});
    named.node.complete();
    const discard = try df.NullTarget(u32).init(&g);
    discard.node.complete();
    discard.node.fault(error.Format);
    try out.print("discard finished:{s} post:{s}\n", .{ Handlers.boolean(discard.node.completion.finished()), try post(&discard.input, 3) });
    const loop = try df.TransformBlock(u32, u32).init(&g, .{}, Handlers.next, &g);
    _ = try loop.output.linkTo(&loop.input, .{ .max_messages = 31 });
    try loop.input.post(0);
    try out.print("circular {d}\n", .{try loop.output.receive(io)});
    loop.node.complete();
    try loop.node.completion.wait(io);
    const publisher = try Buffer.init(&g, .{});
    const observable = try publisher.output.asObservable();
    const one = try Buffer.init(&g, .{});
    const two = try Buffer.init(&g, .{});
    _ = try observable.subscribeTo(&one.input);
    _ = try observable.subscribeTo(&two.input);
    for ([_]u32{ 4, 7, 10 }) |v| try publisher.input.post(v);
    publisher.node.complete();
    try out.print("observe cached:{s} ", .{Handlers.boolean(observable == try publisher.output.asObservable())});
    try drain(one, io, out);
    try out.writeAll(" / ");
    try drain(two, io, out);
    try out.writeByte('\n');
    const pending_reads = try Buffer.init(&g, .{});
    var readers: [5]df.Source(u32).ReceiveRequest = @splat(.{});
    defer for (&readers) |*r| r.cancel();
    for (&readers) |*r| try pending_reads.output.receiveAsync(r);
    for ([_]u32{ 8, 3, 7, 1, 2 }) |v| try pending_reads.input.post(v);
    try out.writeAll("readers");
    for (&readers) |*r| try out.print(" {d}", .{try r.wait(.none)});
    pending_reads.node.complete();
    const counted = try df.TransformManyBlock(u32, u32).init(&g, .{ .capacity = 1 }, struct {
        fn emit(_: *anyopaque, _: *const df.Token, v: u32, sink: *df.Emitter(u32)) !void {
            try sink.emit(v);
        }
    }.emit, &g);
    try counted.input.post(12);
    if (!try counted.output.outputAvailable(io, .none)) return error.MissingValue;
    const pressure = try post(&counted.input, 13);
    try out.print("\nexpand {s} {d}\n", .{ pressure, try counted.output.receive(io) });
    counted.node.complete();
    try counted.node.completion.wait(io);
    try out.flush();
}
