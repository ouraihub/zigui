//! Borrowed document positions for source search, preview reveals and editable jumps.
const std = @import("std");
const ui = @import("zigui_ui");

/// Identity of the selected document and its backing text. Contains no owned data.
pub const Snapshot = struct {
    revision: usize,
    path: usize,
    content: union(enum) {
        preview: struct { rows: usize, count: usize },
        editor: struct { generation: usize, revision: u64 },
    },
};

/// Borrowed rows over the host-bounded text; search needs no copies or line index.
pub const DocumentLines = union(enum) {
    preview: []const []const u8,
    editor: std.mem.SplitIterator(u8, .scalar),

    pub fn next(rows: *DocumentLines) ?[]const u8 {
        switch (rows.*) {
            .preview => |*lines| {
                if (lines.len == 0) return null;
                const row = lines.*[0];
                lines.* = lines.*[1..];
                return row;
            },
            .editor => |*lines| {
                const row = lines.next() orelse return null;
                if (lines.index != null and std.mem.endsWith(u8, row, "\r"))
                    return row[0 .. row.len - 1];
                return row;
            },
        }
    }
};

/// A validated row and byte range, valid only while the snapshot matches.
pub const Target = struct {
    editor_range: ?ui.EditRange = null,
    focus_editor: bool = false,
    center: bool = false,
    snapshot: Snapshot,
    line: usize,
    start: usize,
    end: usize,
    reveal: bool = true,

    /// Reject partial UTF-8 scalars. Editor rows must be slices of the supplied buffer.
    pub fn init(
        snapshot: Snapshot,
        edit: ?*const ui.EditBuffer,
        line: usize,
        bytes: []const u8,
        start: usize,
        end: usize,
        focus_editor: bool,
        center: bool,
    ) ?Target {
        if (start > end or end > bytes.len or
            (start < bytes.len and bytes[start] & 0xc0 == 0x80) or
            (end < bytes.len and bytes[end] & 0xc0 == 0x80)) return null;
        var target: Target = .{
            .snapshot = snapshot,
            .line = line,
            .start = start,
            .end = end,
            .focus_editor = focus_editor,
            .center = center,
        };
        if (edit) |buffer| {
            const offset = @intFromPtr(bytes.ptr) - @intFromPtr(buffer.text().ptr);
            target.editor_range = .{ .start = offset + start, .end = offset + end };
        }
        return target;
    }
};
