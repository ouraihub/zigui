//! `zig build snapshot -- [--out FILE] [--click NAME]...`: renders the counter example with the
//! fake text system and the CPU renderer, after the given clicks, to a PNG. No window.
const std = @import("std");
const ui = @import("zigui_ui");
const Counter = @import("counter").Counter;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var out: []const u8 = "zig-out/snapshot.png";
    var t = try ui.Tester.init(gpa, .{ .size = .{ .w = 320, .h = 160 } });
    defer t.deinit();
    var state: Counter = .{};
    t.frame(ui.View.init(&state, Counter.view));
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (i + 1 == args.len) return usage();
        i += 1;
        if (std.mem.eql(u8, a, "--out")) {
            out = args[i];
        } else if (std.mem.eql(u8, a, "--click")) {
            t.click(args[i]) catch |err| {
                std.debug.print("snapshot: cannot click \"{s}\": {t}\n", .{ args[i], err });
                return error.InvalidArgument;
            };
        } else return usage();
    }
    var pm = try t.render(.white);
    defer pm.deinit(gpa);
    const bytes = try ui.png.encode(gpa, pm);
    defer gpa.free(bytes);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(out)) |d| try cwd.createDirPath(io, d);
    try cwd.writeFile(io, .{ .sub_path = out, .data = bytes });
    std.debug.print("snapshot: wrote {s} ({d}x{d})\n", .{ out, pm.w, pm.h });
}

fn usage() error{InvalidArgument} {
    std.debug.print("usage: snapshot [--out FILE] [--click NAME]...\n", .{});
    return error.InvalidArgument;
}
