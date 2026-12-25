//! Startup checkpoints and explicit frame measurements delivered on the UI thread.
const d3d = @import("../render/d3d11.zig");

/// Renderer used by the first visible content submission.
pub const Presentation = enum { hardware, warp, gdi };

/// Initialization steps in their reporting order.
pub const StartupPhase = enum {
    window_setup,
    create_hwnd,
    bind_hwnd,
    place_window,
    gpu_init,
    first_gdi_frame,
    start_ticker,
    show_window,
    window_created_log,
};

/// Sections timed by explicit frame measurements.
pub const FramePart = enum { before, view, cpu, after };

const Edge = enum { begin, end };

/// Events for initialization, presentation and individual frame sections.
pub const StartupEvent = union(enum) {
    phase: StartupPhase,
    gpu: d3d.InitObserver.Event,
    init_done,
    frame_part: struct { part: FramePart, edge: Edge },
    frame,
    view_begin,
    view_end,
    cpu_begin,
    cpu_end,
    shown,
    presented: Presentation,
};

/// Borrows the host callback and its state for the observation period.
pub const StartupObserver = struct {
    ptr: *anyopaque,
    notify: *const fn (*anyopaque, StartupEvent) void,
};

/// Explicit measurements are independent of the window's startup observer.
pub fn framePart(observer: ?StartupObserver, part: FramePart, edge: Edge) void {
    if (observer) |o| o.notify(o.ptr, .{ .frame_part = .{ .part = part, .edge = edge } });
}
