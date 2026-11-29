const std = @import("std");
const api = @import("uia_api.zig");
const Ptr = *anyopaque;
const Hr = api.Hr;

pub fn Callbacks(comptime Provider: type) type {
    return struct {
        pub fn options(_: Ptr, out: *i32) callconv(.winapi) Hr {
            out.* = 0x02 | 0x10; // ServerSideProvider | ProviderOwnsSetFocus
            return api.ok;
        }
        pub fn pattern(self: Ptr, id: i32, out: *?Ptr) callconv(.winapi) Hr {
            out.* = null;
            return Provider.of(.simple, self).request(.{ .pattern = .{ .kind = id, .out = out } });
        }
        pub fn property(self: Ptr, id: i32, out: *api.Variant) callconv(.winapi) Hr {
            out.* = .{};
            return Provider.of(.simple, self).request(.{ .property = .{ .id = id, .out = out } });
        }
        pub fn host(self: Ptr, out: *?Ptr) callconv(.winapi) Hr {
            out.* = null;
            return Provider.of(.simple, self).request(.{ .host = out });
        }
        pub fn navigate(self: Ptr, direction: i32, out: *?Ptr) callconv(.winapi) Hr {
            out.* = null;
            if (direction < 0 or direction > 4) return api.invalid_arg;
            return Provider.of(.fragment, self).request(.{ .navigate = .{ .direction = direction, .out = out } });
        }
        pub fn runtimeId(self: Ptr, out: *api.Array) callconv(.winapi) Hr {
            out.* = null;
            return Provider.of(.fragment, self).request(.{ .runtime_id = out });
        }
        pub fn bounds(self: Ptr, out: *api.Rect) callconv(.winapi) Hr {
            out.* = .{};
            return Provider.of(.fragment, self).request(.{ .bounds = out });
        }
        pub fn embedded(self: Ptr, out: *api.Array) callconv(.winapi) Hr {
            out.* = null;
            return Provider.of(.fragment, self).request(.embedded);
        }
        pub fn focus(self: Ptr) callconv(.winapi) Hr {
            return Provider.of(.fragment, self).request(.focus);
        }
        pub fn root(self: Ptr, out: *?Ptr) callconv(.winapi) Hr {
            out.* = null;
            return Provider.of(.fragment, self).request(.{ .fragment_root = out });
        }
        pub fn fromPoint(self: Ptr, x: f64, y: f64, out: *?Ptr) callconv(.winapi) Hr {
            out.* = null;
            return Provider.of(.root, self).request(.{ .from_point = .{ .x = x, .y = y, .out = out } });
        }
        pub fn getFocus(self: Ptr, out: *?Ptr) callconv(.winapi) Hr {
            out.* = null;
            return Provider.of(.root, self).request(.{ .get_focus = out });
        }
        pub fn invoke(self: Ptr) callconv(.winapi) Hr {
            return Provider.of(.invoke, self).request(.invoke);
        }
        pub fn toggle(self: Ptr) callconv(.winapi) Hr {
            return Provider.of(.toggle, self).request(.toggle);
        }
        pub fn state(self: Ptr, out: *i32) callconv(.winapi) Hr {
            out.* = 0;
            return Provider.of(.toggle, self).request(.{ .toggle_state = out });
        }
        pub fn set(self: Ptr, value: ?[*:0]const u16) callconv(.winapi) Hr {
            const allocator = std.heap.smp_allocator;
            const text = std.unicode.utf16LeToUtf8Alloc(allocator, if (value) |v| std.mem.span(v) else &.{}) catch |err| return switch (err) {
                error.OutOfMemory => api.out_of_memory,
                else => api.invalid_arg,
            };
            defer allocator.free(text);
            return Provider.of(.value, self).request(.{ .set_value = text });
        }
        pub fn get(self: Ptr, out: *api.Bstr) callconv(.winapi) Hr {
            out.* = null;
            return Provider.of(.value, self).request(.{ .value = out });
        }
        pub fn readOnly(self: Ptr, out: *i32) callconv(.winapi) Hr {
            out.* = 0;
            return Provider.of(.value, self).request(.{ .read_only = out });
        }
    };
}
