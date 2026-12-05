//! Opt-in startup timings. Keep checkpoints in memory and emit one summary after startup.
const std = @import("std");
const console = @import("platform/windows/trace_console.zig");
const Writer = std.Io.Writer;
const Window = @import("zigui_ui").platform.Window;
const phases = std.enums.values(Window.StartupPhase);
const GpuPhase = @import("zigui_ui").platform.d3d11.InitObserver.Phase;
const gpu_phases = std.enums.values(GpuPhase);

const WindowPhase = struct {
    wall_ns: i128 = 0,
    frames: u32 = 0,
    view_ns: i128 = 0,
    cpu_ns: i128 = 0,
};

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
    window_phase: ?Window.StartupPhase = null,
    phase_started: i128 = 0,
    window_phases: [phases.len]WindowPhase = @splat(.{}),
    gpu_started: i128 = 0,
    gpu_ns: [gpu_phases.len]i128 = @splat(0),
    view_started: i128 = 0,
    cpu_started: i128 = 0,
    shown_us: ?u64 = null,
    presented_us: ?u64 = null,
    ready_us: ?u64 = null,
    renderer: ?Window.Presentation = null,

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

    pub fn windowEvent(ptr: *anyopaque, event: Window.StartupEvent) void {
        const self: *Timing = @ptrCast(@alignCast(ptr));
        self.recordWindowEvent(event, nowNs(self.io));
        if (event == .presented) self.reportIfReady();
    }

    fn recordWindowEvent(self: *Timing, event: Window.StartupEvent, now: i128) void {
        switch (event) {
            .phase, .init_done => {
                if (self.window_phase) |phase| self.window_phases[@backingInt(phase)].wall_ns = now - self.phase_started;
                self.window_phase = if (event == .phase) event.phase else null;
                self.phase_started = now;
            },
            .gpu => |sample| switch (sample.edge) {
                .begin => self.gpu_started = now,
                .end => self.gpu_ns[@backingInt(sample.phase)] += now - self.gpu_started,
            },
            .frame => self.window_phases[@backingInt(self.window_phase.?)].frames += 1,
            .view_begin => self.view_started = now,
            .view_end => self.window_phases[@backingInt(self.window_phase.?)].view_ns += now - self.view_started,
            .cpu_begin => self.cpu_started = now,
            .cpu_end => self.window_phases[@backingInt(self.window_phase.?)].cpu_ns += now - self.cpu_started,
            .shown => self.shown_us = micros(now - self.started),
            .presented => |renderer| {
                self.presented_us = micros(now - self.started);
                self.renderer = renderer;
            },
        }
    }

    fn reportIfReady(self: *const Timing) void {
        if (self.shown_us == null or self.ready_us == null or self.presented_us == null) return;
        var buf: [2048]u8 = undefined;
        var w: Writer = .fixed(&buf);
        self.format(&w) catch return;
        const handle = console.openStderr() orelse return;
        _ = console.writeAll(handle, w.buffered());
    }

    fn format(self: *const Timing, w: *Writer) Writer.Error!void {
        try w.print("autocode.startup.timing unit=us shown={d} presented={d} ready={d} gpu_init={d} renderer={s}", .{
            self.shown_us.?, self.presented_us.?, self.ready_us.?, micros(self.window_phases[@backingInt(Window.StartupPhase.gpu_init)].wall_ns), @tagName(self.renderer.?),
        });
        inline for (std.enums.values(Stage)) |stage| {
            try w.print(" {s}={d}", .{ @tagName(stage), self.duration_us[@backingInt(stage)] });
        }
        inline for (phases) |phase| {
            const sample = self.window_phases[@backingInt(phase)];
            const name = @tagName(phase);
            if (phase != .gpu_init) try w.print(" " ++ name ++ "={d}", .{micros(sample.wall_ns)});
            if (sample.frames != 0) try w.print(" " ++ name ++ "_frames={d} " ++ name ++ "_view_us={d} " ++ name ++ "_cpu_us={d}", .{
                sample.frames, micros(sample.view_ns), micros(sample.cpu_ns),
            });
        }
        inline for (gpu_phases) |phase| {
            try w.print(" " ++ @tagName(phase) ++ "={d}", .{micros(self.gpu_ns[@backingInt(phase)])});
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
    var timing: Timing = .{ .io = t.io, .started = 0, .previous = 0, .shown_us = 30, .presented_us = 40, .ready_us = 50, .renderer = .warp };
    timing.duration_us[@backingInt(Stage.window_init)] = 20;
    timing.recordWindowEvent(.{ .phase = .place_window }, 0);
    timing.recordWindowEvent(.frame, 1000);
    timing.recordWindowEvent(.view_begin, 1000);
    timing.recordWindowEvent(.view_end, 3000);
    timing.recordWindowEvent(.cpu_begin, 3000);
    timing.recordWindowEvent(.cpu_end, 6000);
    timing.recordWindowEvent(.{ .phase = .gpu_init }, 7000);
    timing.recordWindowEvent(.{ .gpu = .{ .phase = .gpu_shader_compile, .edge = .begin } }, 8000);
    timing.recordWindowEvent(.{ .gpu = .{ .phase = .gpu_shader_compile, .edge = .end } }, 10000);
    timing.recordWindowEvent(.{ .gpu = .{ .phase = .gpu_shader_compile, .edge = .begin } }, 13000);
    timing.recordWindowEvent(.{ .gpu = .{ .phase = .gpu_shader_compile, .edge = .end } }, 16000);
    timing.recordWindowEvent(.init_done, 19000);
    var buf: [2048]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try timing.format(&w);
    try t.expect(std.mem.startsWith(u8, w.buffered(), "autocode.startup.timing unit=us shown=30 presented=40 ready=50 gpu_init=12 renderer=warp "));
    try t.expect(std.mem.indexOf(u8, w.buffered(), " window_init=20 ") != null);
    try t.expect(std.mem.indexOf(u8, w.buffered(), " place_window=7 place_window_frames=1 place_window_view_us=2 place_window_cpu_us=3 ") != null);
    try t.expect(std.mem.indexOf(u8, w.buffered(), " gpu_shader_compile=5 ") != null);
}

test "startup timing is opt-in even when the environment contains an empty value" {
    const t = std.testing;
    try t.expect(Timing.start(t.io, null) == null);
    try t.expect(Timing.start(t.io, "") == null);
    try t.expect(Timing.start(t.io, "0") == null);
    try t.expect(Timing.start(t.io, "1") != null);
}
