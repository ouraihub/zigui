//! Opt-in startup timings. Keep checkpoints in memory and emit one summary after startup.
const std = @import("std");
const console = @import("platform/windows/trace_console.zig");
const Writer = std.Io.Writer;

pub const Stage = enum {
    args,
    runtime_dirs,
    config,
    logging,
    recent_projects,
    directwrite,
    chat_history,
    agent_engines,
    model_services,
    extensions,
    preferences,
    default_icons,
    window_init,
    routing,
    restore_session,
    first_frame,
    message_loop,
};

pub const Timing = struct {
    io: std.Io,
    started: i128,
    previous: i128,
    duration_us: [std.enums.values(Stage).len]u64 = @splat(0),
    gpu_started: i128 = 0,
    gpu_us: u64 = 0,
    shown_us: ?u64 = null,
    presented_us: ?u64 = null,
    ready_us: ?u64 = null,
    renderer: ?@import("zigui_ui").platform.Window.Presentation = null,

    pub fn start(io: std.Io, value: ?[]const u8) ?Timing {
        if (!std.mem.eql(u8, value orelse return null, "1")) return null;
        const now = nowNs(io);
        return .{ .io = io, .started = now, .previous = now };
    }

    pub fn mark(timing: *?Timing, stage: Stage) void {
        const self = if (timing.*) |*t| t else return;
        const now = nowNs(self.io);
        self.duration_us[@backingInt(stage)] = micros(now - self.previous);
        self.previous = now;
        if (stage == .message_loop) {
            self.ready_us = micros(now - self.started);
            self.reportIfReady();
        }
    }

    pub fn windowEvent(ptr: *anyopaque, event: @import("zigui_ui").platform.Window.StartupEvent) void {
        const self: *Timing = @ptrCast(@alignCast(ptr));
        const now = nowNs(self.io);
        switch (event) {
            .gpu_begin => self.gpu_started = now,
            .gpu_end => self.gpu_us = micros(now - self.gpu_started),
            .shown => self.shown_us = micros(now - self.started),
            .presented => |renderer| {
                self.presented_us = micros(now - self.started);
                self.renderer = renderer;
                self.reportIfReady();
            },
        }
    }

    fn reportIfReady(self: *const Timing) void {
        if (self.shown_us == null or self.ready_us == null or self.presented_us == null) return;
        var buf: [1024]u8 = undefined;
        var w: Writer = .fixed(&buf);
        self.format(&w) catch return;
        const handle = console.openStderr() orelse return;
        _ = console.writeAll(handle, w.buffered());
    }

    fn format(self: *const Timing, w: *Writer) Writer.Error!void {
        try w.print("autocode.startup.timing unit=us shown={d} presented={d} ready={d} gpu_init={d} renderer={s}", .{
            self.shown_us.?, self.presented_us.?, self.ready_us.?, self.gpu_us, @tagName(self.renderer.?),
        });
        inline for (std.enums.values(Stage)) |stage| {
            try w.print(" {s}={d}", .{ @tagName(stage), self.duration_us[@backingInt(stage)] });
        }
        try w.writeByte('\n');
    }
};

fn nowNs(io: std.Io) i128 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

fn micros(ns: i128) u64 {
    return @intCast(@divTrunc(@max(0, ns), std.time.ns_per_us));
}

test "startup timing distinguishes native visibility, frame submission, and loop readiness" {
    const t = std.testing;
    var timing: Timing = .{ .io = t.io, .started = 0, .previous = 0, .shown_us = 30, .presented_us = 40, .ready_us = 50, .gpu_us = 12, .renderer = .warp };
    timing.duration_us[@backingInt(Stage.window_init)] = 20;
    var buf: [1024]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try timing.format(&w);
    try t.expect(std.mem.startsWith(u8, w.buffered(), "autocode.startup.timing unit=us shown=30 presented=40 ready=50 gpu_init=12 renderer=warp "));
    try t.expect(std.mem.indexOf(u8, w.buffered(), " window_init=20 ") != null);
}

test "startup timing is opt-in even when the environment contains an empty value" {
    const t = std.testing;
    try t.expect(Timing.start(t.io, null) == null);
    try t.expect(Timing.start(t.io, "") == null);
    try t.expect(Timing.start(t.io, "0") == null);
    try t.expect(Timing.start(t.io, "1") != null);
}
