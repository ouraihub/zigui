const std = @import("std");
const git = @import("repository.zig");
const t = std.testing;
const io = t.io;
const a = t.allocator;
const Oid = [20]u8;
const Sha = std.crypto.hash.Sha1;

fn oidOf(kind: []const u8, body: []const u8) Oid {
    var h = Sha.init(.{});
    var buf: [32]u8 = undefined;
    h.update(std.fmt.bufPrint(&buf, "{s} {d}\x00", .{ kind, body.len }) catch unreachable);
    h.update(body);
    return h.finalResult();
}

fn zlib(out: *std.ArrayList(u8), bytes: []const u8) !void {
    var w: std.Io.Writer.Allocating = .init(a);
    defer w.deinit();
    var buffer: [256]u8 = undefined;
    var z = try std.compress.flate.Compress.Raw.init(&w.writer, &buffer, .zlib);
    try z.writer.writeAll(bytes);
    try z.finish();
    try out.appendSlice(a, w.written());
}

fn header(out: *std.ArrayList(u8), kind: u8, size: usize) !void {
    var s = size;
    var c: u8 = (kind << 4) | @as(u8, @intCast(s & 0x0f));
    s >>= 4;
    while (s != 0) : (s >>= 7) {
        try out.append(a, c | 0x80);
        c = @intCast(s & 0x7f);
    }
    try out.append(a, c);
}

/// Delta copying `base` then inserting `tail`; both sizes stay below 128.
fn delta(base_len: usize, tail: []const u8) ![]u8 {
    var d: std.ArrayList(u8) = .empty;
    try d.appendSlice(a, &.{ @intCast(base_len), @intCast(base_len + tail.len), 0x90, @intCast(base_len), @intCast(tail.len) });
    try d.appendSlice(a, tail);
    return d.toOwnedSlice(a);
}

test "Git pack reader resolves full, OFS and REF delta objects and rejects mismatched identity" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = "packed base text\n";
    const ofs_body = base ++ "ofs tail\n";
    const loose_body = "loose base\n";
    const ref_body = loose_body ++ "ref tail\n";
    const loose_oid = try git.fixtureObject(tmp.dir, "blob " ++ std.fmt.comptimePrint("{d}", .{loose_body.len}) ++ "\x00" ++ loose_body);

    var pack: std.ArrayList(u8) = .empty;
    defer pack.deinit(a);
    try pack.appendSlice(a, "PACK\x00\x00\x00\x02\x00\x00\x00\x03");
    const base_at = pack.items.len;
    try header(&pack, 3, base.len);
    try zlib(&pack, base);
    const ofs_at = pack.items.len;
    const d1 = try delta(base.len, "ofs tail\n");
    defer a.free(d1);
    try header(&pack, 6, d1.len);
    try pack.append(a, @intCast(ofs_at - base_at));
    try zlib(&pack, d1);
    const ref_at = pack.items.len;
    const d2 = try delta(loose_body.len, "ref tail\n");
    defer a.free(d2);
    try header(&pack, 7, d2.len);
    try pack.appendSlice(a, &loose_oid);
    try zlib(&pack, d2);
    var pack_sum: Oid = undefined;
    Sha.hash(pack.items, &pack_sum, .{});
    try pack.appendSlice(a, &pack_sum);

    const Item = struct { oid: Oid, at: usize };
    var items = [_]Item{
        .{ .oid = oidOf("blob", base), .at = base_at },
        .{ .oid = oidOf("blob", ofs_body), .at = ofs_at },
        .{ .oid = oidOf("blob", ref_body), .at = ref_at },
    };
    std.mem.sort(Item, &items, {}, struct {
        fn lt(_: void, l: Item, r: Item) bool {
            return std.mem.order(u8, &l.oid, &r.oid) == .lt;
        }
    }.lt);
    var idx: std.ArrayList(u8) = .empty;
    defer idx.deinit(a);
    try idx.appendSlice(a, "\xfftOc\x00\x00\x00\x02");
    for (0..256) |byte| {
        var n: u32 = 0;
        for (items) |item| n += @intFromBool(item.oid[0] <= byte);
        try idx.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u32, n)));
    }
    for (items) |item| try idx.appendSlice(a, &item.oid);
    for (items) |_| try idx.appendSlice(a, &.{ 0, 0, 0, 0 });
    for (items) |item| try idx.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u32, @intCast(item.at))));
    try idx.appendSlice(a, &pack_sum);
    var idx_sum: Oid = undefined;
    Sha.hash(idx.items, &idx_sum, .{});
    try idx.appendSlice(a, &idx_sum);

    try tmp.dir.createDirPath(io, ".git/objects/pack");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/objects/pack/pack-test.pack", .data = pack.items });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/objects/pack/pack-test.idx", .data = idx.items });
    const gitdir = try tmp.dir.openDir(io, ".git", .{});
    defer gitdir.close(io);

    var cache: git.PackCache = .{};
    defer cache.deinit(a, io);
    for ([_][]const u8{ base, ofs_body, ref_body }) |body| {
        const raw = try git.readTypedObjectCached(a, io, gitdir, oidOf("blob", body), "blob", 1024, &cache, null);
        defer a.free(raw);
        try t.expectEqualStrings(body, git.payload(raw));
    }
    try t.expectError(error.Invalid, git.readTypedObjectCached(a, io, gitdir, oidOf("blob", base), "tree", 1024, &cache, null));
    try t.expectError(error.TooLarge, git.readTypedObjectCached(a, io, gitdir, oidOf("blob", ofs_body), "blob", 8, &cache, null));
    try t.expectError(error.Unsupported, git.readTypedObjectCached(a, io, gitdir, oidOf("blob", "absent"), "blob", 1024, &cache, null));
}
