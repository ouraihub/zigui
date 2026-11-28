//! Times CPU frame building, layout and instance emission; excludes rasterization.
const std = @import("std");
const ui = @import("zigui_ui");
const Counter = @import("counter").Counter;

const runs = 200;

const List = struct {
    rows: usize,
    fn view(s: *const List, c: *ui.Context) void {
        const list = ui.div(c).column().scrollY().sizeFull().gap(2);
        defer list.end();
        for (0..s.rows) |i| {
            c.keyInt(i);
            const r = ui.div(c).row().h(24).px(8).itemsCenter().gap(8);
            defer r.end();
            ui.textf(c, .{}, "row {d}", .{i});
            ui.spacer(c);
            ui.text(c, "detail", .{});
        }
    }
};

fn virtualView(_: *const u8, c: *ui.Context) void {
    const list = ui.virtualList(c, "Virtual rows", 100_000, 24, c.size.h);
    defer list.end();
    for (list.first..list.stop) |i| {
        c.keyInt(i);
        const row = ui.div(c).row().h(24).px(8).itemsCenter().gap(8);
        defer row.end();
        ui.textf(c, .{}, "row {d}", .{i});
        ui.spacer(c);
        ui.text(c, "detail", .{});
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var counter: Counter = .{};
    try bench(gpa, io, "counter", ui.View.init(&counter, Counter.view));
    const list: List = .{ .rows = 1000 };
    try bench(gpa, io, "list_1000_rows", ui.View.init(&list, List.view));
    const state: u8 = 0;
    try bench(gpa, io, "virtual_list_100000", ui.View.init(&state, virtualView));
}

fn bench(gpa: std.mem.Allocator, io: std.Io, name: []const u8, view: ui.View) !void {
    var t = try ui.Tester.init(gpa, .{ .size = .{ .w = 800, .h = 600 } });
    defer t.deinit();
    t.frame(view); // warm: state, arena and lists reach their size
    const scroll = if (std.mem.eql(u8, name, "virtual_list_100000"))
        try t.find("Virtual rows")
    else
        null;
    var times: [runs]u64 = undefined;
    for (&times) |*ns| {
        const start = std.Io.Timestamp.now(io, .awake);
        if (scroll) |r| t.scrollAt(r.center(), .{ .y = 48 }) else t.frame(view);
        const d = start.durationTo(std.Io.Timestamp.now(io, .awake));
        ns.* = @intCast(d.nanoseconds);
    }
    std.mem.sortUnstable(u64, &times, {}, std.sort.asc(u64));
    const us = 1000.0;
    std.debug.print("{s}: median {d:.1} us, p95 {d:.1} us, {d} boxes, {d} instances\n", .{
        name,
        @as(f64, @floatFromInt(times[runs / 2])) / us,
        @as(f64, @floatFromInt(times[runs * 95 / 100])) / us,
        t.ctx.nodes.items.len,
        t.ctx.instances.items.len,
    });
}
