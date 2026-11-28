//! `zig build demo`: controls and IME with DirectWrite; JSONL logs beside the executable.
const std = @import("std");
const ui = @import("zigui_ui");
const base = @import("zigui_base");
const Counter = @import("counter").Counter;
const Probe = @import("ime_demo.zig").Probe;
const Gallery = @import("gallery").Gallery;
const Containers = @import("container_demo.zig").Demo;
const runtime_dirs = @import("autocode_runtime_dirs");

const State = struct {
    counter: Counter = .{},
    ime: Probe,
    gallery: Gallery = .{},
    containers: Containers,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const exe_dir = try runtime_dirs.openExeDir(io);
    defer exe_dir.close(io);
    const logs = try runtime_dirs.openChild(io, exe_dir, "logs");
    defer logs.close(io);
    var sink = try base.FileSink.open(io, logs, "demo.log", base.FileSink.default_max_bytes);
    defer sink.deinit();
    const log = base.Logger.init(sink.sink(), base.log.ioClock(&io), .info);

    var text = try ui.platform.DirectWriteText.init(gpa, .{ .log = log });
    defer text.deinit();
    var state: State = .{ .ime = Probe.init(gpa), .containers = .{ .io = io } };
    defer state.ime.deinit();
    var win: ui.platform.Window = undefined;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const smoke = args.len == 2 and std.mem.eql(u8, args[1], "--hidden-smoke");
    if (args.len != 1 and !smoke) return error.InvalidArgument;
    try win.init(gpa, text.system(), ui.View.init(&state, view), .{
        .title = "zigui demo",
        .size = .{ .w = 400, .h = 660 },
        .frameless = true,
        .visible = !smoke,
        .gpu = if (smoke) null else .auto,
        .io = io,
        .log = log,
    });
    defer win.deinit();
    win.frame();
    if (smoke) {
        if (win.pixmap == null or win.ctx.regions.items.len != 1) return error.DemoFrameMissing;
        return;
    }
    log.info("demo.app.started", .{});
    win.run();
    log.info("demo.app.closed", .{ .count = state.counter.n });
}

fn view(state: *State, c: *ui.Context) void {
    c.theme = if (state.counter.dark) .dark else .light;
    ui.titleBar(c, "zigui demo");
    const body = ui.scrollArea(c, "Demo contents", @max(0, c.size.h - 32));
    defer body.end();
    {
        const counter = ui.div(c).wFull().h(120);
        defer counter.end();
        Counter.view(&state.counter, c);
    }
    state.ime.view(c);
    state.gallery.view(c);
    state.containers.view(c);
}
