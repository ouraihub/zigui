const std = @import("std");
const crash = @import("autocode_panic_log");
const base = @import("zigui_base");

pub const panic = crash.Panic;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedPanicMode;
    crash.install(init.io, .cwd(), init.gpa);
    const trace: base.TraceId = @fromBackingInt(0x0123456789abcdef);
    if (std.mem.eql(u8, args[1], "active")) {
        const association = trace.associatePanic();
        defer association.restore();
        crashNow();
    }
    if (!std.mem.eql(u8, args[1], "restored")) return error.InvalidPanicMode;
    {
        const association = trace.associatePanic();
        defer association.restore();
    }
    crashNow();
}

fn crashNow() noreturn {
    @panic("fixture-secret C:\\private\\workspace");
}
