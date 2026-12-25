//! TransformMany adapters for direct delegates, task delegates and async iteration.
const std = @import("std");
const df = @import("zigui_dataflow");
const t = std.testing;
const io = t.io;

pub const Many = df.TransformManyBlock(usize, usize);
pub const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };
pub const Mode = enum { direct, task, stream };
pub const delegates = [_]Mode{ .direct, .task };
pub const both = [_]bool{ true, false };

/// A task delegate suspends once for the entire sequence. A stream suspends at each
/// element, keeping the borrowed emitter alive until that individual yield completes.
pub const Sequence = struct {
    out: *df.Emitter(usize),
    stream: bool,

    pub fn emit(self: Sequence, value: usize) !void {
        if (!self.stream) return self.out.emit(value);
        var next = try io.concurrent(df.Emitter(usize).emit, .{ self.out, value });
        try next.await(io);
    }
};

const Body = *const fn (*anyopaque, usize, Sequence) anyerror!void;

pub fn create(
    mode: Mode,
    g: *df.Graph,
    options: df.Options,
    comptime body: Body,
    ctx: *anyopaque,
) !*Many {
    const Adapter = struct {
        fn run(raw: *anyopaque, _: *const df.Token, v: usize, out: *df.Emitter(usize)) anyerror!void {
            try body(raw, v, .{ .out = out, .stream = false });
        }
        fn start(
            raw: *anyopaque,
            token: *const df.Token,
            v: usize,
            out: *df.Emitter(usize),
        ) std.Io.ConcurrentError!Many.Future {
            return io.concurrent(run, .{ raw, token, v, out });
        }
        fn stream(
            raw: *anyopaque,
            _: *const df.Token,
            v: usize,
            out: *df.Emitter(usize),
        ) anyerror!void {
            try body(raw, v, .{ .out = out, .stream = true });
        }
    };
    return switch (mode) {
        .direct => Many.init(g, options, Adapter.run, ctx),
        .task => Many.initAsync(g, options, Adapter.start, ctx),
        .stream => Many.init(g, options, Adapter.stream, ctx),
    };
}

pub fn identity(_: *anyopaque, value: usize, seq: Sequence) !void {
    try seq.emit(value);
}

pub fn block(mode: Mode, g: *df.Graph, options: df.Options) !*Many {
    return create(mode, g, options, identity, g);
}

pub fn done(b: *Many) !void {
    try b.node.completion.waitTimeout(io, limit);
}

fn read(source: *df.Source(usize), ready: *std.Io.Event) !usize {
    defer ready.set(io);
    return source.receive(io);
}

/// A missing or out-of-order result must fail the case, not block the suite.
pub fn receive(source: *df.Source(usize)) !usize {
    if (source.tryReceive()) |v| return v;
    var ready: std.Io.Event = .unset;
    var reader = try io.concurrent(read, .{ source, &ready });
    errdefer _ = reader.cancel(io) catch {};
    try ready.waitTimeout(io, limit);
    return reader.await(io);
}

pub fn expectEmpty(b: *Many) !void {
    try t.expectEqual(0, b.node.metrics().queued);
    try t.expect(b.output.tryReceive() == null);
}

pub const Gate = struct {
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,

    pub fn pause(self: *Gate) !void {
        self.entered.set(io);
        try self.release.waitTimeout(io, limit);
    }
};
