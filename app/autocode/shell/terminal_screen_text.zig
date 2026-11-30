//! Convert visible terminal cells to clipboard text or an explicit HTTP(S) link.
const std = @import("std");
const vt = @import("autocode_terminal_contract");
const Selection = @import("terminal_grid.zig").Selection;

pub fn glyphStart(screen: vt.Screen, index: usize) usize {
    if (index % screen.size.cols != 0 and screen.cells[index].width == 0 and screen.cells[index - 1].width == 2)
        return index - 1;
    return index;
}

pub fn copy(a: std.mem.Allocator, screen: vt.Screen, selection: Selection) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    const cols: usize = screen.size.cols;
    const first = @min(selection.start, selection.end);
    const last = @max(selection.start, selection.end);
    if (cols == 0 or last >= screen.cells.len) return &.{};
    for (screen.cells[first..][0 .. last - first + 1], first..) |cell, i| {
        if (i != first and i % cols == 0) {
            // Padding on a completed screen row is not part of the copied line.
            while (text.items.len != 0 and text.items[text.items.len - 1] == ' ') _ = text.pop();
            try text.append(a, '\n');
        }
        if (cell.width == 0) continue;
        if (cell.conceal or cell.chars[0] == 0) {
            try text.appendNTimes(a, ' ', cell.width);
        } else {
            var encoded: [4]u8 = undefined;
            for (cell.chars) |cp| {
                if (cp == 0) break;
                const n = std.unicode.utf8Encode(cp, &encoded) catch continue;
                try text.appendSlice(a, encoded[0..n]);
            }
        }
    }
    if ((last + 1) % cols == 0) {
        while (text.items.len != 0 and text.items[text.items.len - 1] == ' ') _ = text.pop();
    }
    return text.items;
}

fn delimiter(cp: u21) bool {
    return cp == 0 or cp == ' ' or cp == '"' or cp == '\'' or cp == '<' or cp == '>' or cp == '`';
}

pub fn linkAt(screen: vt.Screen, clicked: usize, buf: []u8) usize {
    const cols: usize = screen.size.cols;
    const row = clicked / cols * cols;
    const hit = glyphStart(screen, clicked) - row;
    // ponytail: no soft-wrap metadata in the snapshot; never join unrelated rows into a URL.
    const cells = screen.cells[row..][0..cols];
    candidate: for (cells[0 .. hit + 1], 0..) |cell, start| {
        if (cell.conceal or (cell.chars[0] != 'h' and cell.chars[0] != 'H')) continue;
        if (start != 0) {
            const before = cells[glyphStart(screen, row + start - 1) - row];
            if (!before.conceal and !delimiter(before.chars[0]) and
                before.chars[0] != '(' and before.chars[0] != '[' and before.chars[0] != '{') continue;
        }
        var end: usize = start;
        var len: usize = 0;
        var parens: usize = 0;
        var brackets: usize = 0;
        var hit_byte: usize = 0;
        while (end < cols) : (end += 1) {
            const item = cells[end];
            if (item.width == 0) continue;
            const cp = item.chars[0];
            if (item.conceal) break;
            if ((cp != 0 and cp < ' ') or cp >= 0x7f or cp == '\\' or item.chars[1] != 0) continue :candidate;
            if (delimiter(cp)) break;
            switch (cp) {
                '(' => parens += 1,
                ')' => {
                    if (parens == 0) break;
                    parens -= 1;
                },
                '[' => brackets += 1,
                ']' => {
                    if (brackets == 0) break;
                    brackets -= 1;
                },
                '{', '}' => break,
                else => {},
            }
            if (len == buf.len) continue :candidate;
            if (end == hit) hit_byte = len;
            buf[len] = @intCast(cp);
            len += 1;
        }
        if (end <= hit) continue;
        while (len > 0 and std.mem.indexOfScalar(u8, ".,;:!?", buf[len - 1]) != null) len -= 1;
        if (hit_byte >= len) continue;
        const url = buf[0..len];
        const parsed = std.Uri.parse(url) catch continue;
        if (!std.ascii.eqlIgnoreCase(parsed.scheme, "http") and !std.ascii.eqlIgnoreCase(parsed.scheme, "https")) continue;
        if (!std.mem.startsWith(u8, url[parsed.scheme.len..], "://")) continue;
        if (parsed.host == null or parsed.user != null or parsed.password != null) continue;
        return len;
    }
    return 0;
}

test "terminal link extraction rejects an invalid URL prefix or credentialed URL" {
    var buf: [vt.max_cols]u8 = undefined;
    for ([_][]const u8{ "file://host/a", "https:///path", "https://user@host/", "https://host\\path", "prefixhttps://host", "https://host/é" }) |line| {
        var cells: [vt.max_cols]vt.Cell = @splat(.{});
        const utf8 = try std.unicode.Utf8View.init(line);
        var decoder = utf8.iterator();
        var count: u16 = 0;
        while (decoder.nextCodepoint()) |cp| : (count += 1) cells[count].chars[0] = cp;
        const screen: vt.Screen = .{ .size = .{ .cols = count, .rows = 1 }, .cells = cells[0..count] };
        try std.testing.expectEqual(@as(usize, 0), linkAt(screen, 3, &buf));
    }
}
