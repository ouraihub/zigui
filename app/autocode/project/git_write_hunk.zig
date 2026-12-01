const std = @import("std");
const builtin = @import("builtin");
const git = @import("git.zig");
const fs = @import("git_write_fs.zig");
const objects = @import("git_write_objects.zig");
const editor = @import("editor_file.zig");

pub const Hunk = struct {
    pub const Range = struct { start: usize, end: usize };

    path: []const u8,
    kind: enum { stage, unstage, restore },
    before: []const u8,
    after: []const u8,
    // Zero-based, half-open byte offsets into the complete before/after files.
    old_range: Range,
    new_range: Range,
    index_digest: ?objects.Oid,
    head_oid: ?objects.Oid,
    head_digest: objects.Oid,
    // Bytes alone cannot distinguish a missing worktree path from an empty file.
    // Required for stage/restore when after is empty.
    work_exists: ?bool = null,
};

const Source = struct { bytes: []const u8 = "", mode: ?u32 = null };

pub const Plan = struct {
    work: ?fs.WorkFile,
    bytes: ?[]const u8,
    mode: u32,

    pub fn entry(self: Plan, store: *objects.Objects, path: []const u8) !?objects.Entry {
        const bytes = self.bytes orelse return null;
        return .{ .path = path, .oid = try store.put("blob", bytes, null), .mode = self.mode };
    }
};

pub fn plan(store: *objects.Objects, root: std.Io.Dir, hunk: Hunk, indexed: ?objects.Entry, baseline: ?objects.Entry) !Plan {
    if (hunk.before.len > editor.max_bytes or hunk.after.len > editor.max_bytes) return error.TooLarge;
    if (!editor.validText(hunk.before) or !editor.validText(hunk.after)) return error.Unsupported;
    const staged = try blob(store, indexed);
    const work = if (hunk.kind != .unstage) try fs.workFile(store.a, store.io, root, hunk.path) else null;
    if (hunk.kind != .unstage) {
        const exists = hunk.work_exists orelse if (hunk.after.len != 0) true else return error.InvalidHunk;
        if ((work != null) != exists) return error.WorkspaceChanged;
    }
    const before = if (hunk.kind == .unstage) try blob(store, baseline) else staged;
    const after = if (hunk.kind == .unstage) staged else if (work) |file| Source{
        .bytes = file.bytes,
        .mode = if (builtin.os.tag == .windows) staged.mode orelse (if (baseline) |base| base.mode else file.mode) else file.mode,
    } else Source{};
    if (!std.mem.eql(u8, before.bytes, hunk.before) or !std.mem.eql(u8, after.bytes, hunk.after)) return error.WorkspaceChanged;
    if (before.mode == null and after.mode == null or
        before.mode != null and after.mode != null and before.mode.? != after.mode.?) return error.Unsupported;
    if (hunk.kind == .restore and (before.mode == null or after.mode == null)) return error.Unsupported;

    const old = try span(before.bytes, hunk.old_range);
    const new = try span(after.bytes, hunk.new_range);
    const whole = old.len == before.bytes.len and new.len == after.bytes.len;
    const forward = hunk.kind == .stage;
    const target = if (forward) before else after;
    const source = if (forward) after else before;
    const range = if (forward) hunk.old_range else hunk.new_range;
    const replacement = if (forward) new else old;
    const mode = target.mode orelse source.mode.?;
    if (whole) return .{ .work = work, .bytes = if (source.mode != null) source.bytes else null, .mode = mode };
    if (target.mode == null) return error.Unsupported;
    const remaining = target.bytes.len - (range.end - range.start);
    if (remaining + replacement.len > editor.max_bytes) return error.TooLarge;
    const bytes = try std.mem.concat(store.a, u8, &.{ target.bytes[0..range.start], replacement, target.bytes[range.end..] });
    if (!editor.validText(bytes)) return error.InvalidHunk;
    return .{ .work = work, .bytes = bytes, .mode = mode };
}

fn blob(store: *objects.Objects, entry: ?objects.Entry) !Source {
    const item = entry orelse return .{};
    if (!objects.regular(item.mode)) return error.Unsupported;
    const raw = try store.read("blob", item.oid);
    return .{ .bytes = git.payload(raw), .mode = item.mode };
}

fn span(bytes: []const u8, range: Hunk.Range) ![]const u8 {
    if (range.start > range.end or range.end > bytes.len) return error.InvalidHunk;
    return bytes[range.start..range.end];
}
