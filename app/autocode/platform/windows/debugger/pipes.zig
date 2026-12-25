//! Windows pipe transport for DAP attach and bounded detach.
const std = @import("std");

// Windows anonymous pipes support PIPE_NOWAIT on the write handle. Do not let
// an unresponsive adapter block detach while its input buffer is full.
pub const AttachPipe = struct {
    const Io = std.Io;
    const w = std.os.windows;
    const io_ms = 600;

    reader: Io.Reader,
    writer: Io.Writer,
    rx: Io.File,
    tx: w.HANDLE,
    io: Io,
    read_deadline: u64 = 0,

    pub fn init(io: Io, rx: Io.File, tx: Io.File, rx_buffer: []u8, tx_buffer: []u8) !AttachPipe {
        const nowait: u32 = 1; // PIPE_NOWAIT, byte mode
        if (!SetNamedPipeHandleState(tx.handle, &nowait, null, null).toBool()) return error.AttachUnsupported;
        return .{
            .reader = .{ .vtable = &.{ .stream = stream }, .buffer = rx_buffer, .seek = 0, .end = 0 },
            .writer = .{ .vtable = &.{ .drain = drain }, .buffer = tx_buffer },
            .rx = rx,
            .tx = tx.handle,
            .io = io,
        };
    }

    pub fn beginFrame(self: *AttachPipe) void {
        self.read_deadline = GetTickCount64() + io_ms;
    }

    fn stream(reader: *Io.Reader, writer: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *AttachPipe = @fieldParentPtr("reader", reader);
        if (limit == .nothing) return 0;
        const dest = limit.slice(try writer.writableSliceGreedy(1));
        while (GetTickCount64() < self.read_deadline) {
            const bytes = pipeAvailable(self.rx) orelse return error.EndOfStream;
            if (bytes != 0) {
                const n = self.rx.readStreaming(self.io, &.{dest[0..@min(bytes, dest.len)]}) catch return error.ReadFailed;
                if (n == 0) return error.EndOfStream;
                writer.advance(n);
                return n;
            }
            self.io.sleep(.fromMilliseconds(10), .awake) catch return error.ReadFailed;
        }
        return error.ReadFailed;
    }

    fn drain(writer: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *AttachPipe = @fieldParentPtr("writer", writer);
        if (writer.end != 0) return writer.consume(try self.sendBytes(writer.buffered()));
        for (data, 0..) |bytes, i| {
            if (bytes.len != 0 and (i + 1 != data.len or splat != 0)) return self.sendBytes(bytes);
        }
        return 0;
    }

    fn sendBytes(self: *AttachPipe, bytes: []const u8) Io.Writer.Error!usize {
        const deadline = GetTickCount64() + io_ms;
        while (GetTickCount64() < deadline) {
            var count: u32 = 0;
            if (!WriteFile(self.tx, bytes.ptr, @intCast(bytes.len), &count, null).toBool()) return error.WriteFailed;
            if (count != 0) return count;
            self.io.sleep(.fromMilliseconds(10), .awake) catch return error.WriteFailed;
        }
        return error.WriteFailed;
    }

    extern "kernel32" fn SetNamedPipeHandleState(w.HANDLE, *const u32, ?*u32, ?*u32) callconv(.winapi) w.BOOL;
    extern "kernel32" fn WriteFile(w.HANDLE, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) w.BOOL;
};

pub fn pipeAvailable(file: std.Io.File) ?u32 {
    var bytes: u32 = 0;
    return if (PeekNamedPipe(file.handle, null, 0, null, &bytes, null).toBool()) bytes else null;
}

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn PeekNamedPipe(std.os.windows.HANDLE, ?*anyopaque, u32, ?*u32, *u32, ?*u32) callconv(.winapi) std.os.windows.BOOL;
