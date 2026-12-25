const std = @import("std");
const df = @import("zigui_dataflow");
const t = std.testing;
const io = t.io;
const Source = df.Source(u32);
const Buffer = df.BufferBlock(u32);

test "typed selection consumes only the matching source" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const a = try df.BufferBlock(u32).init(&g, .{});
    const b = try df.BufferBlock([]const u8).init(&g, .{});
    try a.input.post(42);
    const first = try df.choose2(io, &a.output, &b.output);
    switch (first) {
        .first => |value| try t.expectEqual(@as(u32, 42), value),
        .second => return error.UnexpectedChoice,
    }
    try b.input.post("ok");
    const c = try df.BufferBlock(bool).init(&g, .{});
    try c.input.post(false);
    const second = try df.choose2(io, &a.output, &b.output);
    switch (second) {
        .first => return error.UnexpectedChoice,
        .second => |value| try t.expectEqualStrings("ok", value),
    }
    try t.expect(!(try df.choose3(io, &a.output, &b.output, &c.output)).third);
}

test "heterogeneous choice closes after all sources finish" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const a = try df.BufferBlock(u32).init(&g, .{});
    const b = try df.BufferBlock(i32).init(&g, .{});
    a.node.complete();
    b.node.complete();
    try t.expectError(error.Closed, df.choose2(io, &a.output, &b.output));
}

// DIFF: null is unrepresentable. Empty selections and ports owned by different graphs fail explicitly.
test "DataflowBlockExtensionsTests.TestChoose_ArgumentValidation" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var other = df.Graph.init(t.allocator, io);
    defer other.deinit();
    const a = try Buffer.init(&g, .{});
    const b = try Buffer.init(&other, .{});
    try a.input.post(1);
    try t.expectError(error.Closed, Source.choose(io, &.{}));
    try t.expectError(error.DifferentGraph, Source.choose(io, &.{ &a.output, &b.output }));
    try t.expectEqual(1, a.output.tryReceive().?);
}

fn ready(comptime n: usize) !void {
    for (0..n + 1) |branch| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        var ports: [n]*Source = undefined;
        for (&ports, 0..) |*p, i| {
            const b = try Buffer.init(&g, .{});
            p.* = &b.output;
            if (branch == i or branch == n) try b.input.post(@intCast(i + 1 + @as(usize, if (branch == n) n else 0)));
        }
        const choice = try Source.choose(io, &ports);
        try t.expectEqual(if (branch == n) @as(usize, 0) else branch, choice.index);
        try t.expectEqual(branch + 1, choice.value);
        for (ports, 0..) |p, i| try t.expectEqual(@as(usize, @intFromBool(branch == n and i != 0)), p.node.metrics().queued);
    }
}

test "DataflowBlockExtensionsTests.TestChoose2_DataAlreadyAvailable" {
    try ready(2);
}
test "DataflowBlockExtensionsTests.TestChoose3_DataAlreadyAvailable" {
    try ready(3);
}

fn basic(comptime n: usize) !void {
    for (0..n + 2) |k| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        var blocks: [n]*Buffer = undefined;
        var ports: [n]*Source = undefined;
        for (&blocks, &ports) |*b, *p| {
            b.* = try Buffer.init(&g, .{});
            p.* = &b.*.output;
        }
        var future = try io.concurrent(Source.choose, .{ io, &ports });
        defer _ = future.cancel(io) catch null;
        if (k == n) {
            for (blocks) |b| b.node.complete();
            try t.expectError(error.Closed, future.await(io));
        } else if (k == n + 1) {
            try t.expectError(error.Canceled, future.cancel(io));
            for (blocks) |b| {
                try b.input.post(44);
                try t.expectEqual(44, b.output.tryReceive().?);
            }
        } else {
            try blocks[k].input.post(42);
            try blocks[k].input.post(43);
            const result = try future.await(io);
            try t.expectEqual(k, result.index);
            try t.expectEqual(42, result.value);
            try t.expectEqual(43, blocks[k].output.tryReceive().?);
        }
    }
}
// DIFF: homogeneous ports, caller handles the result; all closed yields Closed, not a canceled Task.
test "DataflowBlockExtensionsTests.TestChoose2_BasicFunctionality" {
    try basic(2);
}
// DIFF: homogeneous ports, no per-choice TaskScheduler.
test "DataflowBlockExtensionsTests.TestChoose3_BasicFunctionality" {
    try basic(3);
}

fn handle(choice: Source.Choice) error{ InvalidOperation, InvalidCast, Format }!void {
    return switch (choice.index) {
        0 => error.InvalidOperation,
        1 => error.InvalidCast,
        else => error.Format,
    };
}
fn failure(comptime n: usize) !void {
    const errors = [_]anyerror{ error.InvalidOperation, error.InvalidCast, error.Format };
    for (0..n) |winner| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        var ports: [n]*Source = undefined;
        var blocks: [n]*Buffer = undefined;
        for (&ports, &blocks) |*port, *b| {
            b.* = try Buffer.init(&g, .{});
            port.* = &b.*.output;
        }
        try blocks[winner].input.post(42);
        const choice = try Source.choose(io, &ports);
        for (blocks, 0..) |b, k| if (k != winner) {
            try b.input.post(43);
        };
        try t.expectError(errors[winner], handle(choice));
        for (blocks, 0..) |b, k| try t.expectEqual(@as(?u32, if (k == winner) null else 43), b.output.tryReceive());
    }
}
// DIFF: a failed caller-side handler does not roll back the chosen item.
test "DataflowBlockExtensionsTests.TestChoose2_Exceptions" {
    try failure(2);
}
// DIFF: handler errors belong to the caller, not an asynchronous Task.
test "DataflowBlockExtensionsTests.TestChoose3_Exceptions" {
    try failure(3);
}

// DIFF: no temporary link handles. A canceled waiter must not intercept later data.
test "DataflowBlockExtensionsTests.TestChoose_LinkTracking" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    const c = try Buffer.init(&g, .{});
    const d = try Buffer.init(&g, .{});
    const ports = [_]*Source{ &b.output, &c.output, &d.output };
    for (2..4) |n| {
        var waiter = try io.concurrent(Source.choose, .{ io, ports[0..n] });
        try t.expectError(error.Canceled, waiter.cancel(io));
        try b.input.post(1);
        try t.expectEqual(1, b.output.tryReceive().?);
    }
}
fn compete(ports: []const *Source) !usize {
    var first: usize = 0;
    for (0..250) |_| {
        const item = try Source.choose(io, ports);
        try t.expectEqual(item.index, item.value);
        first += @intFromBool(item.index == 0);
    }
    return first;
}
// DIFF: four concurrent consumers issue 1000 choices rather than allocating 1000 threads.
test "DataflowBlockExtensionsTests.TestChoose_ManyConcurrent" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const a = try Buffer.init(&g, .{ .capacity = 1000 });
    const b = try Buffer.init(&g, .{ .capacity = 1000 });
    const ports = [_]*Source{ &a.output, &b.output };
    var tasks: [4]std.Io.Future(@typeInfo(@TypeOf(compete)).@"fn".return_type.?) = undefined;
    var count: usize = 0;
    defer for (tasks[0..count]) |*task| {
        _ = task.cancel(io) catch continue;
    };
    for (&tasks) |*task| {
        task.* = try io.concurrent(compete, .{&ports});
        count += 1;
    }
    for (0..1000) |_| {
        try a.input.post(0);
        try b.input.post(1);
    }
    var first: usize = 0;
    for (&tasks) |*task| first += try task.await(io);
    try t.expectEqual(1000 - first, a.node.metrics().queued);
    try t.expectEqual(first, b.node.metrics().queued);
}

test "DataflowBlockExtensionsTests.TestChoose_ConsumeToAccept" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try df.BroadcastBlock(u32).initClone(&g, .{}, struct {
        fn twice(v: u32) u32 {
            return v * 2;
        }
    }.twice);
    const ports = [_]*Source{ &b.output, &b.output };
    var f = try io.concurrent(Source.choose, .{ io, &ports });
    defer _ = f.cancel(io) catch null;
    try b.input.post(42);
    const choice = try f.await(io);
    try t.expectEqual(0, choice.index);
    try t.expectEqual(84, choice.value);
    try t.expectEqual(84, b.output.tryReceive().?);
}
