//! One status scan shares its Git pack cache and byte limits across tracked and new files.
const std = @import("std");
const git = @import("repository.zig");
const Change = @import("autocode_project_contract").GitChange;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const Oid = @import("autocode_project_contract").GitOid;
const Error = git.Error || error{Canceled};
const mib = 1024 * 1024;
pub const max_stats_file = 256 * 1024;
pub const Entry = struct { mode: u32, oid: Oid };

pub const Reader = struct {
    allocator: Allocator,
    retained: Allocator,
    io: std.Io,
    gitdir: Dir,
    cancel: *const std.atomic.Value(bool),
    packs: git.PackCache = .{},
    object_bytes: usize = 32 * mib,
    stats_bytes: usize = 4 * mib,
    diff_bytes: usize = 4 * mib,

    pub fn deinit(self: *Reader) void {
        self.packs.deinit(self.allocator, self.io);
    }

    pub fn object(self: *Reader, id: Oid, kind: []const u8, limit: usize) Error![]u8 {
        if (self.object_bytes < 64) return error.TooLarge;
        const bytes = try git.readTypedObjectCached(
            self.allocator,
            self.io,
            self.gitdir,
            id,
            kind,
            @min(limit, self.object_bytes),
            &self.packs,
            self.cancel,
        );
        self.object_bytes -= bytes.len;
        return bytes;
    }

    pub fn blob(self: *Reader, id: Oid) ?[]u8 {
        if (self.stats_bytes == 0 or self.cancel.load(.acquire)) return null;
        const limit = @min(max_stats_file, self.stats_bytes);
        const raw = self.object(id, "blob", limit) catch {
            self.stats_bytes -= limit;
            return null;
        };
        self.stats_bytes -= raw.len;
        return raw;
    }

    pub fn stagedDiff(self: *Reader, before: ?Entry, after: ?Entry) Error!?Change.Diff {
        const old: ?[]u8 = if (before) |entry| self.blob(entry.oid) orelse return null else null;
        defer if (old) |raw| self.allocator.free(raw);
        const new: ?[]u8 = if (after) |entry| self.blob(entry.oid) orelse return null else null;
        defer if (new) |raw| self.allocator.free(raw);
        return self.retainDiff(
            if (old) |raw| git.payload(raw) else "",
            if (new) |raw| git.payload(raw) else "",
        );
    }

    pub fn retainDiff(self: *Reader, before: []const u8, after: []const u8) Error!?Change.Diff {
        const bytes = before.len + after.len;
        if (bytes > self.diff_bytes) return null;
        const old_lines = git.textLines(before) orelse return null;
        const new_lines = git.textLines(after) orelse return null;
        if (old_lines > git.max_mark_lines or new_lines > git.max_mark_lines) return null;
        self.diff_bytes -= bytes;
        const a = self.retained;
        return .{ .before = try a.dupe(u8, before), .after = try a.dupe(u8, after) };
    }

    pub fn addedDiff(self: *Reader, dir: Dir, name: []const u8, size: u64) Error!?Change.Diff {
        const limit = @min(max_stats_file, self.stats_bytes);
        if (size > limit or limit == 0 or self.cancel.load(.acquire)) return null;
        const data = git.readBounded(self.allocator, self.io, dir, name, limit) catch {
            self.stats_bytes -= limit;
            return null;
        };
        defer self.allocator.free(data);
        self.stats_bytes -= @max(1, data.len);
        return self.retainDiff("", data);
    }
};
