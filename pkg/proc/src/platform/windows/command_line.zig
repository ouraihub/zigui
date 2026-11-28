//! Windows CRT argument quoting. Adapted from Zig std.Io.Threaded.argvToCommandLineWindows.
const std = @import("std");

/// Mutable NUL-terminated command line for CreateProcessW. Caller owns the result.
pub fn encode(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
) error{ InvalidArgument, InvalidWtf8, OutOfMemory, CommandLineTooLong }![:0]u16 {
    if (argv.len == 0 or argv[0].len == 0) return error.InvalidArgument;
    // argv[0] uses special CRT parsing rules; a quote is also illegal in an executable path.
    if (std.mem.findScalar(u8, argv[0], '"') != null) return error.InvalidArgument;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);
    for (argv, 0..) |arg, i| {
        if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidArgument;
        if (i != 0) try line.append(allocator, ' ');
        const quote = for (arg) |c| {
            if (c <= ' ' or c == '"') break true;
        } else arg.len == 0;
        if (!quote) {
            try line.appendSlice(allocator, arg);
            continue;
        }
        try line.append(allocator, '"');
        if (i == 0) {
            try line.appendSlice(allocator, arg);
        } else {
            var slashes: usize = 0;
            for (arg) |c| {
                if (c == '\\') {
                    slashes += 1;
                    continue;
                }
                try line.appendNTimes(allocator, '\\', if (c == '"') 2 * slashes + 1 else slashes);
                try line.append(allocator, c);
                slashes = 0;
            }
            try line.appendNTimes(allocator, '\\', 2 * slashes);
        }
        try line.append(allocator, '"');
    }
    const result = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, line.items);
    errdefer allocator.free(result);
    if (result.len >= 32767) return error.CommandLineTooLong;
    return result;
}
