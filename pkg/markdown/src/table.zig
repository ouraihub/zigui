//! Allocation-free Markdown table recognition and row iteration.
const std = @import("std");

/// Alignment requested by the delimiter cell.
pub const Alignment = enum { left, center, right };

/// Iterate borrowed cells, retaining escapes and code delimiters for inline parsing.
pub const Cells = struct {
    remaining: []const u8,
    saw_pipe: bool = false,
    missing_closers: u32 = 0,

    /// Strip the optional leading pipe. Only the scanner can tell whether a final
    /// pipe is a delimiter or escaped content.
    pub fn init(line: []const u8) Cells {
        const row = std.mem.trim(u8, line, &std.ascii.whitespace);
        if (row.len != 0 and row[0] == '|')
            return .{ .remaining = row[1..], .saw_pipe = true };
        return .{ .remaining = row };
    }

    /// Adjacent delimiters yield an empty cell, but a trailing pipe ends the row.
    pub fn next(self: *Cells) ?[]const u8 {
        const row = self.remaining;
        if (row.len == 0) return null;
        if (self.findPipe()) |at| {
            self.saw_pipe = true;
            self.remaining = row[at + 1 ..];
            return std.mem.trim(u8, row[0..at], &std.ascii.whitespace);
        }
        self.remaining = row[row.len..];
        return std.mem.trim(u8, row, &std.ascii.whitespace);
    }

    fn findPipe(self: *Cells) ?usize {
        const row = self.remaining;
        var pos: usize = 0;
        while (pos < row.len) {
            const at = pos;
            pos += 1;
            switch (row[at]) {
                '|' => return at,
                '$', '\\' => {
                    if (@import("inline.zig").formula(row, at)) |expression| {
                        pos = expression.source.end;
                    } else if (row[at] == '\\' and pos < row.len) pos += 1;
                },
                '`' => {
                    while (pos < row.len and row[pos] == '`') pos += 1;
                    const width = pos - at;
                    // Match the inline parser's 32-tick limit. A failed search
                    // rules out this width for all remaining cells.
                    if (width > 32) continue;
                    const bit = @as(u32, 1) << @intCast(width - 1);
                    if (self.missing_closers & bit != 0) continue;
                    if (@import("inline.zig").codeEnd(row, pos, width)) |end| {
                        pos = end + width;
                    } else {
                        self.missing_closers |= bit;
                    }
                },
                else => {},
            }
        }
        return null;
    }
};

/// True for a structural pipe, including an optional outer pipe.
pub fn hasPipe(line: []const u8) bool {
    var cells: Cells = .{ .remaining = line };
    return cells.findPipe() != null;
}

/// A delimiter is at least three dashes with at most one colon on either side.
pub fn alignment(cell: []const u8) ?Alignment {
    const text = std.mem.trim(u8, cell, &std.ascii.whitespace);
    if (text.len < 3) return null;
    const left = text[0] == ':';
    const right = text[text.len - 1] == ':';
    const dashes = text[@intFromBool(left) .. text.len - @intFromBool(right)];
    if (dashes.len < 3 or std.mem.indexOfNone(u8, dashes, "-") != null) return null;
    if (!right) return .left;
    return if (left) .center else .right;
}

/// Validate both rows together. A pipe-free header above `---` is not a table.
pub fn columns(header: []const u8, separator: []const u8) ?usize {
    var names = Cells.init(header);
    var delimiters = Cells.init(separator);
    var count: usize = 0;
    while (delimiters.next()) |cell| {
        if (alignment(cell) == null or names.next() == null) return null;
        count += 1;
    }
    if (count == 0 or !names.saw_pipe or names.next() != null) return null;
    return count;
}
