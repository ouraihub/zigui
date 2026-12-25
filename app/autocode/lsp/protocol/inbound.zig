//! Bounded stdout framing and JSON-RPC decoding for the LSP reader thread.
const std = @import("std");
const proc = @import("zigui_proc");
const rpc = @import("protocol.zig");

/// Owns the frame scratch, not the pipe reader or decoded messages.
pub const Inbound = struct {
    frames: proc.StdioReader,
    body: []u8,

    pub fn init(gpa: std.mem.Allocator, pipe: *std.Io.Reader) !Inbound {
        const body = try gpa.alloc(u8, rpc.max_frame_bytes);
        return .{ .frames = proc.StdioReader.init(pipe, body), .body = body };
    }

    pub fn deinit(self: *Inbound, gpa: std.mem.Allocator) void {
        gpa.free(self.body);
        self.* = undefined;
    }

    /// Decodes one message into the caller's arena; EOF ends the server connection.
    pub fn next(self: *Inbound, arena: std.mem.Allocator) !rpc.Value {
        const frame = (try self.frames.next()) orelse return error.ServerDisconnected;
        return rpc.envelope(frame, arena);
    }
};

/// Drains diagnostics independently so a full stderr pipe cannot block the server.
pub fn drainStderr(io: std.Io, file: std.Io.File) void {
    var buffer: [8192]u8 = undefined;
    while (true) _ = file.readStreaming(io, &.{&buffer}) catch return;
}
