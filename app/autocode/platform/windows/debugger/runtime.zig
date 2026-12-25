const std = @import("std");
const pipes = @import("pipes.zig");
const proc = @import("zigui_proc");
const tcp = @import("tcp.zig");
const Io = std.Io;

pub fn pollChild(ctx: ?*anyopaque, io: Io) !bool {
    const child: *proc.Child = @ptrCast(@alignCast(ctx.?));
    const bytes = pipes.pipeAvailable(child.stdoutFile()) orelse return error.AdapterExited;
    if (bytes == 0) return (try child.waitTimeout(0)) != null;
    _ = io;
    return true;
}

pub fn pollTcp(ctx: ?*anyopaque, _: Io) !bool {
    return tcp.Connection.ready(ctx.?);
}

pub fn drainPipe(io: Io, file: Io.File, stop: ?*const std.atomic.Value(bool)) void {
    var scratch: [8192]u8 = undefined;
    while (true) {
        const len = if (stop) |done| blk: {
            if (done.load(.acquire)) return;
            const bytes = pipes.pipeAvailable(file) orelse return;
            if (bytes == 0) {
                io.sleep(.fromMilliseconds(25), .awake) catch return;
                continue;
            }
            break :blk @min(bytes, scratch.len);
        } else scratch.len;
        if ((file.readStreaming(io, &.{scratch[0..len]}) catch return) == 0) return;
    }
}
