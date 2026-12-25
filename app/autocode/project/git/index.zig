//! Read-only SHA-1 Git index v2/v3 decoder. Entries borrow the supplied bytes.
const std = @import("std");
const Sha = std.crypto.hash.Sha1;
const Oid = [Sha.digest_length]u8;
const Error = error{ Invalid, Unsupported, TooLarge };

pub const Entry = struct {
    path: []const u8,
    oid: Oid,
    mode: u32,
    conflict: bool,
    skip_worktree: bool,
    intent_to_add: bool,
};

pub const Reader = struct {
    body: []const u8,
    version: u32,
    remaining: u32,
    pos: usize = 12,

    pub fn init(raw: []const u8, max_entries: usize) Error!Reader {
        if (raw.len < 12 + Sha.digest_length or !std.mem.eql(u8, raw[0..4], "DIRC")) return error.Invalid;
        const version = be(u32, raw[4..]);
        if (version != 2 and version != 3) return error.Unsupported;
        const count = be(u32, raw[8..]);
        if (count > max_entries) return error.TooLarge;
        const body = raw[0 .. raw.len - Sha.digest_length];
        var digest: Oid = undefined;
        Sha.hash(body, &digest, .{});
        // Git writes a zero trailer when index.skipHash is enabled.
        const trailer = raw[body.len..];
        if (!std.mem.allEqual(u8, trailer, 0) and !std.mem.eql(u8, &digest, trailer)) return error.Unsupported;
        return .{ .body = body, .version = version, .remaining = count };
    }

    pub fn next(self: *Reader) Error!?Entry {
        if (self.remaining == 0) return null;
        const body = self.body;
        const start = self.pos;
        if (body.len - start < 64) return error.Invalid;
        const flags = be(u16, body[start + 60 ..]);
        const mode = be(u32, body[start + 24 ..]);
        if (!validMode(mode)) return error.Unsupported;
        const oid = body[start + 40 ..][0..Sha.digest_length].*;
        var pos = start + 62;
        var extra: u16 = 0;
        if (flags & 0x4000 != 0) {
            if (self.version == 2) return error.Invalid;
            extra = be(u16, body[pos..]);
            if (extra & ~@as(u16, 0x6000) != 0) return error.Unsupported;
            pos += 2;
        }
        const end = std.mem.indexOfScalarPos(u8, body, pos, 0) orelse return error.Invalid;
        if (flags & 0xfff != @min(end - pos, 0xfff)) return error.Invalid;
        const next_pos = start + std.mem.alignForward(usize, end + 1 - start, 8);
        if (next_pos > body.len) return error.Invalid;
        self.pos = next_pos;
        self.remaining -= 1;
        return .{
            .path = body[pos..end],
            .mode = mode,
            .oid = oid,
            .conflict = flags & 0x3000 != 0,
            .skip_worktree = extra & 0x4000 != 0 or flags & 0x8000 != 0,
            .intent_to_add = extra & 0x2000 != 0,
        };
    }

    pub fn finish(self: Reader, cancel: *const std.atomic.Value(bool)) (Error || error{Canceled})!void {
        if (self.remaining != 0) return error.Invalid;
        const body = self.body;
        var pos = self.pos;
        while (pos < body.len) {
            if (cancel.load(.acquire)) return error.Canceled;
            if (body.len - pos < 8) return error.Invalid;
            if (!std.ascii.isUpper(body[pos])) return error.Unsupported; // Required extension, e.g. link/sdir.
            const size = be(u32, body[pos + 4 ..]);
            pos += 8;
            if (size > body.len - pos) return error.Invalid;
            pos += size;
        }
    }
};

/// Regular files, symbolic links and gitlinks are the supported leaf modes.
pub fn validMode(mode: u32) bool {
    return switch (mode) {
        0o100644, 0o100755, 0o120000, 0o160000 => true,
        else => false,
    };
}

fn be(comptime T: type, bytes: []const u8) T {
    return std.mem.readInt(T, bytes[0..@sizeOf(T)], .big);
}
