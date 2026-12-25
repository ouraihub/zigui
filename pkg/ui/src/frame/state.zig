//! Widget state kept between frames by box id: a text field's caret, a scroll offset, an
//! animation. An entry not used for two frames is freed. Application data does not belong
//! here; it lives in the application's own state.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Id = @import("../core/types.zig").Id;

const Entry = struct {
    last_seen: u64,
    type_id: usize,
    ptr: *anyopaque,
    destroy: *const fn (*anyopaque, Allocator) void,
};

pub const StateStore = struct {
    map: std.AutoHashMapUnmanaged(Id, Entry) = .empty,

    pub fn deinit(s: *StateStore, gpa: Allocator) void {
        var it = s.map.valueIterator();
        while (it.next()) |e| e.destroy(e.ptr, gpa);
        s.map.deinit(gpa);
        s.* = undefined;
    }

    /// The state of type `T` for box `id`, made from `T`'s defaults on first use. A box asks
    /// for one type only: asking with another type is a programming error.
    pub fn use(
        s: *StateStore,
        gpa: Allocator,
        comptime T: type,
        id: Id,
        frame: u64,
    ) Allocator.Error!*T {
        const gop = try s.map.getOrPut(gpa, id);
        if (gop.found_existing) {
            std.debug.assert(gop.value_ptr.type_id == typeId(T));
            gop.value_ptr.last_seen = frame;
            return @ptrCast(@alignCast(gop.value_ptr.ptr));
        }
        const p = gpa.create(T) catch |err| {
            s.map.removeByPtr(gop.key_ptr);
            return err;
        };
        p.* = .{};
        gop.value_ptr.* = .{
            .last_seen = frame,
            .type_id = typeId(T),
            .ptr = p,
            .destroy = destroyFn(T),
        };
        return p;
    }

    /// The state of type `T` for box `id` if it has one; does not count as a use.
    pub fn get(s: *const StateStore, comptime T: type, id: Id) ?*T {
        const e = s.map.get(id) orelse return null;
        std.debug.assert(e.type_id == typeId(T));
        return @ptrCast(@alignCast(e.ptr));
    }

    pub fn count(s: *const StateStore) usize {
        return s.map.count();
    }

    /// Frees entries last used before `frame - 1`. `scratch` holds the doomed ids briefly.
    pub fn sweep(
        s: *StateStore,
        gpa: Allocator,
        scratch: Allocator,
        frame: u64,
    ) Allocator.Error!void {
        var doomed: std.ArrayList(Id) = .empty;
        var it = s.map.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.last_seen + 1 < frame) try doomed.append(scratch, kv.key_ptr.*);
        }
        for (doomed.items) |id| {
            const kv = s.map.fetchRemove(id).?;
            kv.value.destroy(kv.value.ptr, gpa);
        }
    }
};

fn typeId(comptime T: type) usize {
    const Tag = struct {
        const t = T;
        var byte: u8 = 0;
    };
    _ = Tag.t;
    return @intFromPtr(&Tag.byte);
}

fn destroyFn(comptime T: type) *const fn (*anyopaque, Allocator) void {
    return struct {
        fn destroy(p: *anyopaque, gpa: Allocator) void {
            const t: *T = @ptrCast(@alignCast(p));
            if (@hasDecl(T, "deinit")) t.deinit(gpa);
            gpa.destroy(t);
        }
    }.destroy;
}

const testing = std.testing;

test "state persists while used and is freed two frames after its last use" {
    const Counter = struct { n: u32 = 7 };
    var s: StateStore = .{};
    defer s.deinit(testing.allocator);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = try s.use(testing.allocator, Counter, 1, 1);
    try testing.expectEqual(@as(u32, 7), a.n);
    a.n = 9;
    try s.sweep(testing.allocator, arena.allocator(), 2);
    const b = try s.use(testing.allocator, Counter, 1, 2);
    try testing.expectEqual(@as(u32, 9), b.n);
    try s.sweep(testing.allocator, arena.allocator(), 3);
    try testing.expectEqual(@as(usize, 1), s.count());
    try s.sweep(testing.allocator, arena.allocator(), 4);
    try testing.expectEqual(@as(usize, 0), s.count());
}

test "an entry's deinit runs when it is swept" {
    const Owned = struct {
        buf: []u8 = &.{},
        pub fn deinit(o: *@This(), gpa: Allocator) void {
            gpa.free(o.buf);
        }
    };
    var s: StateStore = .{};
    defer s.deinit(testing.allocator);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const o = try s.use(testing.allocator, Owned, 5, 1);
    o.buf = try testing.allocator.alloc(u8, 16);
    try s.sweep(testing.allocator, arena.allocator(), 10);
    // testing.allocator reports the buffer as leaked if deinit did not run.
    try testing.expectEqual(@as(usize, 0), s.count());
}
