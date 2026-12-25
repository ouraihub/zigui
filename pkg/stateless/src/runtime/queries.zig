const std = @import("std");
const resolution = @import("resolution.zig");
const api = @import("../model/types.zig");
const Io = std.Io;
const QueryError = api.QueryError;
const ListError = QueryError || error{BufferTooSmall};

/// Defaults are used by tag-only queries, never to invent arguments for fire().
fn defaultValue(comptime T: type) T {
    return switch (@typeInfo(T)) {
        .void => {},
        .int, .float => 0,
        .bool => false,
        .optional => null,
        .@"enum" => std.enums.fromInt(T, 0) orelse
            @compileError("no zero enum tag; pass the payload to permittedEvents"),
        .@"struct" => |s| blk: {
            var out: T = undefined;
            inline for (s.field_names, s.field_types, s.field_attrs) |name, Field, attr| {
                if (!attr.@"comptime") @field(out, name) = defaultValue(Field);
            }
            break :blk out;
        },
        .pointer => |p| blk: {
            if (p.size != .slice) @compileError("pass the pointer payload to permittedEvents");
            break :blk std.mem.zeroes(T);
        },
        else => @compileError("no default value; pass the payload to permittedEvents"),
    };
}

pub fn Queries(comptime M: type) type {
    const T = M.Trigger;
    const Detail = M.Info.TriggerInfo;
    return struct {
        pub fn event(tag: T) M.Input {
            if (M.Input == T) return tag;
            return switch (tag) {
                inline else => |key| @unionInit(
                    M.Input,
                    @tagName(key),
                    comptime defaultValue(Detail.payloadType(key)),
                ),
            };
        }

        pub fn tags(m: *const M, buf: []T, io: ?Io) ListError![]T {
            return collect(m, T, buf, io);
        }
        pub fn details(m: *const M, buf: []Detail, io: ?Io) ListError![]Detail {
            return collect(m, Detail, buf, io);
        }
        fn collect(m: *const M, comptime Item: type, buf: []Item, io: ?Io) ListError![]Item {
            var len: usize = 0;
            const source = m.state();
            for (std.enums.values(T)) |tag| {
                const candidate = event(tag);
                const choice = try resolution.resolve(M, m, source, &candidate, io, null);
                if (choice != .matched) continue;
                if (len == buf.len) return error.BufferTooSmall;
                buf[len] = if (Item == T) tag else .{ .value = tag };
                len += 1;
            }
            return buf[0..len];
        }
    };
}
