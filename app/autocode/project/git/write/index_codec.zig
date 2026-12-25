//! Accept only writable Git indexes and preserve untouched entry bytes on encode.
const std = @import("std");
const index = @import("../index.zig");
const objects = @import("objects.zig");
const fs = @import("../fs.zig");
const Entry = objects.Entry;
const Allocator = std.mem.Allocator;
const Sha = std.crypto.hash.Sha1;

pub const max_index = 16 * 1024 * 1024;

pub fn read(a: Allocator, raw: ?[]const u8, patterns: ?[]const []const u8) !std.ArrayList(Entry) {
    const data = raw orelse return .empty;
    var reader = try index.Reader.init(data, objects.max_entries);
    var out = try std.ArrayList(Entry).initCapacity(a, reader.remaining);
    while (reader.remaining != 0) {
        const start = reader.pos;
        const entry = (try reader.next()).?;
        if (patterns) |p| try fs.checkPrivate(p, entry.path);
        if (data[start + 60] & 0x40 != 0) return error.Unsupported;
        const path_start = start + 62;
        const padding = data[path_start + entry.path.len .. reader.pos];
        if (!std.mem.allEqual(u8, padding, 0)) return error.Invalid;
        if (!fs.validPath(entry.path) or entry.conflict or entry.intent_to_add or
            entry.skip_worktree or !objects.regular(entry.mode) or
            std.mem.allEqual(u8, &entry.oid, 0)) return error.Unsupported;
        out.appendAssumeCapacity(.{
            .path = entry.path,
            .oid = entry.oid,
            .mode = entry.mode,
            .index_record = data[start..reader.pos],
        });
    }
    try finishIndex(reader);
    try objects.validate(out.items);
    return out;
}

fn finishIndex(reader: index.Reader) !void {
    const cancel: std.atomic.Value(bool) = .init(false);
    reader.finish(&cancel) catch |err| switch (err) {
        error.Canceled => unreachable,
        else => |e| return e,
    };
    var rest = reader.body[reader.pos..];
    while (rest.len != 0) {
        // Only discard understood cache extensions; e.g. do not discard REUC's
        // recorded conflict resolutions or rewrite a linked/sparse index.
        const signature = rest[0..4];
        for ([_][]const u8{ "TREE", "UNTR", "FSMN", "EOIE", "IEOT" }) |cache| {
            if (std.mem.eql(u8, signature, cache)) break;
        } else return error.Unsupported;
        const len = std.mem.readInt(u32, rest[4..8], .big);
        rest = rest[8 + len ..];
    }
}

pub fn encode(a: Allocator, entries: []const Entry) ![]const u8 {
    var len: usize = 12 + Sha.digest_length;
    for (entries) |entry| {
        len += if (entry.index_record.len != 0) entry.index_record.len else entrySize(entry.path);
    }
    if (len > max_index) return error.TooLarge;
    const raw = try a.alloc(u8, len);
    @memcpy(raw[0..4], "DIRC");
    std.mem.writeInt(u32, raw[4..8], 2, .big);
    std.mem.writeInt(u32, raw[8..12], @intCast(entries.len), .big);
    var pos: usize = 12;
    for (entries) |entry| {
        if (entry.index_record.len != 0) {
            @memcpy(raw[pos..][0..entry.index_record.len], entry.index_record);
            pos += entry.index_record.len;
            continue;
        }
        const out = raw[pos..][0..entrySize(entry.path)];
        @memset(out, 0); // Force Git to re-stat just the touched path.
        std.mem.writeInt(u32, out[24..28], entry.mode, .big);
        @memcpy(out[40..60], &entry.oid);
        std.mem.writeInt(u16, out[60..62], @intCast(@min(entry.path.len, 0xfff)), .big);
        @memcpy(out[62..][0..entry.path.len], entry.path);
        pos += out.len;
    }
    Sha.hash(raw[0..pos], raw[pos..][0..Sha.digest_length], .{});
    return raw;
}

fn entrySize(path: []const u8) usize {
    return std.mem.alignForward(usize, 63 + path.len, 8);
}
