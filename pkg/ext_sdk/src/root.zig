//! Autocode's offline ABI v1, shared by the Zig guest and native host.
const std = @import("std");

/// Version returned by the guest before the host sends a request.
pub const version: u32 = 1;
/// Capacity of the shared request/response buffer in bytes.
pub const capacity = 4096;

/// Host-filtered candidates; both fields are required, and null means absent.
pub const Request = struct {
    configured_path: ?[]const u8,
    discovered_path: ?[]const u8,
};

/// A proposed path, not permission to launch it.
pub const Response = struct { path: []const u8 };

/// Exports the v1 entry points for a freestanding guest. The callback borrows the request
/// and its result must remain valid until serialization finishes. Null means no candidate.
pub fn register(comptime select: fn (Request) ?Response) void {
    const Guest = struct {
        var buffer: [capacity]u8 = undefined;

        fn abiVersion() callconv(.c) u32 {
            return version;
        }

        fn bufferOffset() callconv(.c) u32 {
            return @intFromPtr(&buffer);
        }

        fn call(len: u32) callconv(.c) i32 {
            if (len > buffer.len) return -1;
            const input = buffer[0..len];
            if (!std.unicode.utf8ValidateSlice(input)) return -1;
            var scratch: [capacity * 4]u8 = undefined;
            var allocator = std.heap.FixedBufferAllocator.init(&scratch);
            const request = std.json.parseFromSliceLeaky(Request, allocator.allocator(), input, .{ .allocate = .alloc_always }) catch return -1;
            const response = select(request) orelse return 0;
            var out = std.Io.Writer.fixed(&buffer);
            std.json.Stringify.value(response, .{}, &out) catch return -1;
            return @intCast(out.buffered().len);
        }
    };
    @export(&Guest.abiVersion, .{ .name = "autocode_abi_version" });
    @export(&Guest.bufferOffset, .{ .name = "autocode_buffer" });
    @export(&Guest.call, .{ .name = "autocode_call" });
}
