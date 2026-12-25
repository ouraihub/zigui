//! JSONC conveniences over Zig's strict JSON value parser.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// JSON normalization and decoding errors.
pub const Error = Allocator.Error || error{InvalidJson};

/// Returns values owned by the supplied arena; the original source is not retained.
pub fn parse(arena: Allocator, scratch: Allocator, source: []const u8) Error!std.json.Value {
    const bytes = try normalize(scratch, source);
    defer scratch.free(bytes);
    return parseNormalized(arena, bytes);
}

/// Replaces comments, BOM and trailing commas with spaces without changing byte offsets.
pub fn normalize(gpa: Allocator, source: []const u8) Error![]u8 {
    const bytes = try gpa.dupe(u8, source);
    errdefer gpa.free(bytes);
    if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) @memset(bytes[0..3], ' ');
    var i: usize = 0;
    var in_string = false;
    var previous: ?usize = null;
    var trailing_comma: ?usize = null;
    while (i < bytes.len) {
        const byte = bytes[i];
        if (in_string) {
            if (byte == '\\' and i + 1 < bytes.len) {
                i += 2;
                continue;
            }
            if (byte == '"') {
                in_string = false;
                previous = i;
            }
            i += 1;
            continue;
        }
        if (byte == '/' and i + 1 < bytes.len) {
            const start = i;
            switch (bytes[i + 1]) {
                '/' => {
                    i += 2;
                    while (i < bytes.len and bytes[i] != '\n' and bytes[i] != '\r') : (i += 1) {}
                },
                '*' => {
                    i += 2;
                    while (i + 1 < bytes.len and !(bytes[i] == '*' and bytes[i + 1] == '/')) {
                        i += 1;
                    }
                    if (i + 1 >= bytes.len) return error.InvalidJson;
                    i += 2;
                },
                else => {},
            }
            if (i != start) {
                // Whitespace, not deletion: a comment cannot join two JSON tokens.
                @memset(bytes[start..i], ' ');
                continue;
            }
        }
        switch (byte) {
            ' ', '\t', '\r', '\n' => {},
            else => {
                if (byte == ']' or byte == '}') {
                    if (trailing_comma) |comma| bytes[comma] = ' ';
                }
                trailing_comma = null;
                if (byte == ',') {
                    if (previous) |p| switch (bytes[p]) {
                        '[', '{', ',' => {},
                        else => trailing_comma = i,
                    };
                }
                if (byte == '"') in_string = true;
                previous = i;
            },
        }
        i += 1;
    }
    return bytes;
}

pub fn parseNormalized(arena: Allocator, bytes: []const u8) Error!std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidJson,
    };
}

/// Looks up a field only if `value` is an object.
pub fn field(value: std.json.Value, key: []const u8) ?std.json.Value {
    return if (value == .object) value.object.get(key) else null;
}
