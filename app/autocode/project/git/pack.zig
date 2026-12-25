//! Bounded SHA-1 Git pack reader: IDX v2, PACK v2/v3, OFS/REF deltas.
//! Opens `objects` and `pack` one component at a time without following links,
//! keeps one validated handle per pack and streams each object from its offset.
const std = @import("std");
const git = @import("repository.zig");
const Directory = @import("../links.zig").Directory;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const Oid = [20]u8;
const Sha = std.crypto.hash.Sha1;

const Error = git.Error || error{Canceled};
const Cancel = ?*const std.atomic.Value(bool);
const max_packs = 256;
const max_index_bytes = 128 * 1024 * 1024;
const max_chain = 512;
/// Inflated and reconstructed bytes one lookup may produce across its delta chain.
const max_work = 64 * 1024 * 1024;
const fan_end = 8 + 256 * 4;

const Pack = struct { file: File, size: u64, index: []u8, count: usize };
const Location = struct { pack: *const Pack, offset: u64 };
/// A canonical "kind size\0body" buffer; `start` is the body offset.
const Object = struct { raw: []u8, start: usize, kind: u3 };

pub const Cache = struct {
    packs: []Pack = &.{},
    cataloged: bool = false,

    pub fn deinit(self: *Cache, a: Allocator, io: Io) void {
        for (self.packs) |pack| {
            pack.file.close(io);
            a.free(pack.index);
        }
        a.free(self.packs);
        self.* = .{};
    }

    /// Returns the canonical raw object; the caller verifies kind, size and identity.
    /// `error.Unsupported` means no pack holds `oid`.
    pub fn read(self: *Cache, a: Allocator, io: Io, gitdir: Dir, oid: Oid, limit: usize, cancel: Cancel) Error![]u8 {
        try check(cancel);
        if (!self.cataloged) try self.catalog(a, io, gitdir, cancel);
        const start = try self.find(oid) orelse return error.Unsupported;
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var resolver: Resolver = .{ .cache = self, .a = a, .io = io, .gitdir = gitdir, .cancel = cancel, .window = &window };
        return resolver.resolve(start, limit);
    }

    fn find(self: *const Cache, oid: Oid) Error!?Location {
        for (self.packs) |*pack| if (try lookup(pack, oid)) |offset| return .{ .pack = pack, .offset = offset };
        return null;
    }

    fn catalog(self: *Cache, a: Allocator, io: Io, gitdir: Dir, cancel: Cancel) Error!void {
        var list: std.ArrayList(Pack) = .empty;
        defer {
            for (list.items) |pack| {
                pack.file.close(io);
                a.free(pack.index);
            }
            list.deinit(a);
        }
        if (try openChild(io, gitdir, "objects", false)) |objects| {
            defer objects.close(io);
            if (try openChild(io, objects, "pack", true)) |dir| {
                defer dir.close(io);
                var it = dir.iterate();
                while (it.next(io) catch return error.ReadFailed) |entry| {
                    try check(cancel);
                    if (entry.kind != .file or !std.mem.startsWith(u8, entry.name, "pack-") or !std.mem.endsWith(u8, entry.name, ".idx")) continue;
                    if (list.items.len == max_packs) return error.TooLarge;
                    try list.ensureUnusedCapacity(a, 1);
                    // An idx without its pack is a transient state of `git repack`; skip it.
                    list.appendAssumeCapacity(try openPack(a, io, dir, entry.name) orelse continue);
                }
            }
        }
        self.packs = try list.toOwnedSlice(a);
        self.cataloged = true;
    }
};

fn openChild(io: Io, parent: Dir, name: []const u8, iterate: bool) Error!?Dir {
    const opened = Directory.open(io, parent, name, iterate) catch |err|
        return if (err == error.FileNotFound) null else error.Unsupported;
    return opened.dir;
}

fn openFile(io: Io, dir: Dir, name: []const u8) Error!?struct { file: File, size: u64 } {
    const file = dir.openFile(io, name, .{ .allow_directory = false, .follow_symlinks = false }) catch |err|
        return if (err == error.FileNotFound) null else error.ReadFailed;
    errdefer file.close(io);
    const stat = file.stat(io) catch return error.ReadFailed;
    if (stat.kind != .file) return error.Unsupported;
    return .{ .file = file, .size = stat.size };
}

fn openPack(a: Allocator, io: Io, dir: Dir, idx_name: []const u8) Error!?Pack {
    var name_buf: [Dir.max_name_bytes]u8 = undefined;
    const stem = idx_name[0 .. idx_name.len - ".idx".len];
    const pack_name = std.fmt.bufPrint(&name_buf, "{s}.pack", .{stem}) catch return error.Unsupported;
    const idx = try openFile(io, dir, idx_name) orelse return null;
    defer idx.file.close(io);
    if (idx.size > max_index_bytes) return error.TooLarge;
    const pack = try openFile(io, dir, pack_name) orelse return null;
    errdefer pack.file.close(io);
    const index = try a.alloc(u8, @intCast(idx.size));
    errdefer a.free(index);
    if ((idx.file.readPositionalAll(io, index, 0) catch return error.ReadFailed) != index.len) return error.ReadFailed;
    const count = try validIndex(index);
    var header: [12]u8 = undefined;
    var trailer: [20]u8 = undefined;
    if (pack.size < header.len + trailer.len) return error.Invalid;
    if ((pack.file.readPositionalAll(io, &header, 0) catch return error.ReadFailed) != header.len or
        (pack.file.readPositionalAll(io, &trailer, pack.size - trailer.len) catch return error.ReadFailed) != trailer.len)
        return error.ReadFailed;
    const version = be(u32, header[4..]);
    if (!std.mem.eql(u8, header[0..4], "PACK")) return error.Invalid;
    if (version != 2 and version != 3) return error.Unsupported;
    // The idx records the pack checksum; a mismatch means the pair is from different repacks.
    if (be(u32, header[8..]) != count or !std.mem.eql(u8, &trailer, index[index.len - 40 ..][0..20])) return error.Invalid;
    return .{ .file = pack.file, .size = pack.size, .index = index, .count = count };
}

/// Validates the IDX v2 layout and returns its object count.
fn validIndex(index: []const u8) Error!usize {
    if (index.len < fan_end + 40 or !std.mem.eql(u8, index[0..4], "\xfftOc")) return error.Invalid;
    if (be(u32, index[4..]) != 2) return error.Unsupported;
    var previous: u32 = 0;
    for (0..256) |i| {
        const value = be(u32, index[8 + i * 4 ..]);
        if (value < previous) return error.Invalid;
        previous = value;
    }
    const count: usize = previous;
    const fixed = fan_end + count * 28 + 40;
    if (index.len < fixed or (index.len - fixed) % 8 != 0) return error.Invalid;
    var digest: Oid = undefined;
    Sha.hash(index[0 .. index.len - 20], &digest, .{});
    if (!std.mem.eql(u8, &digest, index[index.len - 20 ..])) return error.Invalid;
    return count;
}

fn lookup(pack: *const Pack, oid: Oid) Error!?u64 {
    const index = pack.index;
    var lo: usize = if (oid[0] == 0) 0 else be(u32, index[8 + (@as(usize, oid[0]) - 1) * 4 ..]);
    var hi: usize = be(u32, index[8 + @as(usize, oid[0]) * 4 ..]);
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, index[fan_end + mid * 20 ..][0..20], &oid)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => {
                const offsets = fan_end + pack.count * 24;
                const small = be(u32, index[offsets + mid * 4 ..]);
                if (small & 0x8000_0000 == 0) return small;
                const large = offsets + pack.count * 4 + @as(usize, small & 0x7fff_ffff) * 8;
                if (large + 8 > index.len - 40) return error.Invalid;
                return be(u64, index[large..]);
            },
        }
    }
    return null;
}

const Resolver = struct {
    cache: *const Cache,
    a: Allocator,
    io: Io,
    gitdir: Dir,
    cancel: Cancel,
    window: []u8,
    work: usize = max_work,

    fn resolve(self: *Resolver, start: Location, limit: usize) Error![]u8 {
        var deltas: std.ArrayList([]u8) = .empty;
        defer {
            for (deltas.items) |delta| self.a.free(delta);
            deltas.deinit(self.a);
        }
        var at = start;
        var current = while (true) {
            try check(self.cancel);
            if (deltas.items.len == max_chain) return error.TooLarge;
            if (at.offset < 12 or at.offset >= at.pack.size - 20) return error.Invalid;
            var buffer: [4096]u8 = undefined;
            var file = at.pack.file.reader(self.io, &buffer);
            file.seekTo(at.offset) catch return error.ReadFailed;
            const in = &file.interface;
            const first = try byte(in);
            var size: usize = first & 0x0f;
            var more = first & 0x80 != 0;
            var shift: u6 = 4;
            while (more) : (shift += 7) {
                const next = try byte(in);
                if (shift > 57) return error.Invalid;
                size |= @as(usize, next & 0x7f) << shift;
                more = next & 0x80 != 0;
            }
            const cap = if (deltas.items.len == 0) limit else git.max_object_bytes;
            switch (@as(u3, @intCast((first >> 4) & 7))) {
                1, 2, 3, 4 => |kind| {
                    const object = try self.alloc(kind, size, cap);
                    errdefer self.a.free(object.raw);
                    try self.inflate(in, object.raw[object.start..]);
                    break object;
                },
                6 => {
                    var c = try byte(in);
                    var distance: u64 = c & 0x7f;
                    while (c & 0x80 != 0) {
                        if (distance > std.math.maxInt(u64) >> 8) return error.Invalid;
                        c = try byte(in);
                        distance = ((distance + 1) << 7) | (c & 0x7f);
                    }
                    if (distance == 0 or distance > at.offset) return error.Invalid;
                    try self.pushDelta(&deltas, in, size);
                    at.offset -= distance;
                },
                7 => {
                    const base = (in.takeArray(20) catch |err| return streamError(err)).*;
                    try self.pushDelta(&deltas, in, size);
                    at = try self.cache.find(base) orelse break try self.loose(base);
                },
                else => return error.Invalid,
            }
        };
        errdefer self.a.free(current.raw);
        var i = deltas.items.len;
        while (i > 0) {
            i -= 1;
            const next = try self.apply(current, deltas.items[i], if (i == 0) limit else git.max_object_bytes);
            self.a.free(current.raw);
            current = next;
        }
        return current.raw;
    }

    fn pushDelta(self: *Resolver, deltas: *std.ArrayList([]u8), in: *Io.Reader, size: usize) Error!void {
        try self.charge(size);
        try deltas.ensureUnusedCapacity(self.a, 1);
        const delta = try self.a.alloc(u8, size);
        errdefer self.a.free(delta);
        try self.inflate(in, delta);
        deltas.appendAssumeCapacity(delta);
    }

    fn inflate(self: *Resolver, in: *Io.Reader, out: []u8) Error!void {
        var zlib: std.compress.flate.Decompress = .init(in, .zlib, self.window);
        zlib.reader.readSliceAll(out) catch return error.Invalid;
    }

    /// A REF base outside every pack must be a loose object with matching identity.
    fn loose(self: *Resolver, oid: Oid) Error!Object {
        const raw = try git.readLooseOptional(self.a, self.io, self.gitdir, oid, git.max_object_bytes) orelse return error.Unsupported;
        errdefer self.a.free(raw);
        var actual: Oid = undefined;
        Sha.hash(raw, &actual, .{});
        if (!std.mem.eql(u8, &actual, &oid)) return error.Invalid;
        const nul = std.mem.indexOfScalar(u8, raw, 0) orelse return error.Invalid;
        const space = std.mem.indexOfScalar(u8, raw[0..nul], ' ') orelse return error.Invalid;
        const kind: u3 = for (names, 1..) |name, k| {
            if (std.mem.eql(u8, raw[0..space], name)) break @intCast(k);
        } else return error.Invalid;
        try self.charge(raw.len);
        return .{ .raw = raw, .start = nul + 1, .kind = kind };
    }

    fn apply(self: *Resolver, base: Object, delta: []const u8, cap: usize) Error!Object {
        const source = base.raw[base.start..];
        var p: usize = 0;
        if (try varint(delta, &p) != source.len) return error.Invalid;
        const object = try self.alloc(base.kind, try varint(delta, &p), cap);
        errdefer self.a.free(object.raw);
        const out = object.raw[object.start..];
        var written: usize = 0;
        while (p < delta.len) {
            try check(self.cancel);
            const op = delta[p];
            p += 1;
            if (op & 0x80 == 0) {
                if (op == 0 or op > delta.len - p or op > out.len - written) return error.Invalid;
                @memcpy(out[written..][0..op], delta[p..][0..op]);
                p += op;
                written += op;
                continue;
            }
            var offset: usize = 0;
            var size: usize = 0;
            for (0..7) |bit| if (op & (@as(u8, 1) << @intCast(bit)) != 0) {
                if (p == delta.len) return error.Invalid;
                const value = @as(usize, delta[p]) << @intCast(8 * (bit % 4));
                if (bit < 4) offset |= value else size |= value;
                p += 1;
            };
            if (size == 0) size = 0x10000;
            if (offset > source.len or size > source.len - offset or size > out.len - written) return error.Invalid;
            @memcpy(out[written..][0..size], source[offset..][0..size]);
            written += size;
        }
        if (written != out.len) return error.Invalid;
        return object;
    }

    fn alloc(self: *Resolver, kind: u3, size: usize, cap: usize) Error!Object {
        if (size > cap) return error.TooLarge;
        var header: [32]u8 = undefined;
        const prefix = std.fmt.bufPrint(&header, "{s} {d}\x00", .{ names[kind - 1], size }) catch unreachable;
        try self.charge(prefix.len + size);
        const raw = try self.a.alloc(u8, prefix.len + size);
        @memcpy(raw[0..prefix.len], prefix);
        return .{ .raw = raw, .start = prefix.len, .kind = kind };
    }

    fn charge(self: *Resolver, bytes: usize) Error!void {
        if (bytes > self.work) return error.TooLarge;
        self.work -= bytes;
    }
};

const names = [_][]const u8{ "commit", "tree", "blob", "tag" };

fn byte(in: *Io.Reader) Error!u8 {
    return in.takeByte() catch |err| streamError(err);
}

fn streamError(err: Io.Reader.Error) Error {
    return if (err == error.EndOfStream) error.Invalid else error.ReadFailed;
}

fn varint(bytes: []const u8, pos: *usize) Error!usize {
    var result: usize = 0;
    var shift: u6 = 0;
    while (pos.* < bytes.len) : (shift += 7) {
        const c = bytes[pos.*];
        pos.* += 1;
        if (shift > 57) return error.Invalid;
        result |= @as(usize, c & 0x7f) << shift;
        if (c & 0x80 == 0) return result;
    }
    return error.Invalid;
}

fn check(cancel: Cancel) error{Canceled}!void {
    if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
}

fn be(comptime T: type, bytes: []const u8) T {
    return std.mem.readInt(T, bytes[0..@sizeOf(T)], .big);
}

test {
    _ = @import("pack_test.zig");
}
