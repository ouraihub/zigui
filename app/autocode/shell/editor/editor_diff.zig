//! Bounded, read-only line comparison between the selected disk snapshot and the draft.
const std = @import("std");
const ui = @import("zigui_ui");
const E = @import("autocode_settings_contract").editor;
const Hunk = @import("autocode_project_contract").GitHunk;

pub const Style = enum { unified, split };
const Pair = struct { old: ?[]const u8 = null, new: ?[]const u8 = null, changed: bool = false, removed: bool = false, header: ?Hunk = null };

pub const HunkRows = struct {
    context: *anyopaque,
    draw: *const fn (*anyopaque, *ui.Context, Hunk) void,
};

fn rows(a: std.mem.Allocator, old: []const []const u8, new: []const []const u8) []Pair {
    const out = a.alloc(Pair, old.len + new.len) catch @panic("out of memory");
    var i: usize = 0;
    var j: usize = 0;
    var n: usize = 0;
    while (i < old.len or j < new.len) : (n += 1) {
        if (i == old.len) {
            out[n] = .{ .new = new[j], .changed = true };
            j += 1;
        } else if (j == new.len) {
            out[n] = .{ .old = old[i], .changed = true };
            i += 1;
        } else if (std.mem.eql(u8, old[i], new[j])) {
            out[n] = .{ .old = old[i], .new = new[j] };
            i += 1;
            j += 1;
        } else {
            // Look ahead a fixed number of lines to align nearby insertions/deletions.
            var added: ?usize = null;
            var removed: ?usize = null;
            for (1..9) |delta| {
                if (j + delta < new.len and std.mem.eql(u8, old[i], new[j + delta])) added = delta;
                if (i + delta < old.len and std.mem.eql(u8, old[i + delta], new[j])) removed = delta;
                if (added != null or removed != null) break;
            }
            if (added != null and removed == null) {
                out[n] = .{ .new = new[j], .changed = true };
                j += 1;
            } else if (removed != null) {
                out[n] = .{ .old = old[i], .changed = true };
                i += 1;
            } else {
                out[n] = .{ .old = old[i], .new = new[j], .changed = true };
                i += 1;
                j += 1;
            }
        }
    }
    return out[0..n];
}

pub fn draw(c: *ui.Context, old: []const []const u8, text: []const u8, prefs: *const E.Settings, lang: ?[]const u8, height: f32, font_size: f32) void {
    drawComparison(c, old, text, prefs, lang, height, font_size, false, null);
}

pub fn drawGit(c: *ui.Context, before: []const u8, after: []const u8, prefs: *const E.Settings, height: f32, changes_only: bool, controls: ?HunkRows) void {
    drawComparison(c, gitLines(c.alloc(), before), after, prefs, null, height, c.theme.font_size, changes_only, .{ .controls = controls });
}

const GitView = struct { controls: ?HunkRows };

fn gitLines(a: std.mem.Allocator, bytes: []const u8) [][]const u8 {
    const n = std.mem.count(u8, bytes, "\n") + @intFromBool(bytes.len != 0 and bytes[bytes.len - 1] != '\n');
    const lines = a.alloc([]const u8, n) catch @panic("Git diff lines");
    var pos: usize = 0;
    for (lines) |*line| {
        const end = if (std.mem.indexOfScalarPos(u8, bytes, pos, '\n')) |i| i + 1 else bytes.len;
        line.* = bytes[pos..end];
        pos = end;
    }
    return lines;
}

fn drawComparison(c: *ui.Context, old: []const []const u8, text: []const u8, prefs: *const E.Settings, lang: ?[]const u8, height: f32, font_size: f32, changes_only: bool, git: ?GitView) void {
    c.key("draft-difference");
    const box = ui.div(c).wFull();
    defer box.end();
    const width = if (c.rectOf(box.id())) |rect| rect.w else c.size.w;
    const min = prefs.number(.minimum_split_diff_width, null);
    const split = prefs.choice(Style, .diff_view_style, null) == .split and (min == 0 or width >= min * c.text.width("0", .{ .mono = true, .size = font_size }));
    const a = c.alloc();
    const new = if (git != null) gitLines(a, text) else blk: {
        const lines = a.alloc([]const u8, if (text.len == 0) 0 else 1 + std.mem.count(u8, text, "\n")) catch @panic("out of memory");
        var iter = std.mem.splitScalar(u8, text, '\n');
        for (lines) |*line| line.* = iter.next().?;
        break :blk lines;
    };
    const aligned = rows(a, old, new);
    const hunk_controls = if (git) |view| view.controls else null;
    const decorated = if (hunk_controls != null) hunkRows(a, aligned) else aligned;
    const visible = if (changes_only) changedRows(decorated) else decorated;
    const inline_rows = if (split) visible else unified(a, visible);
    const minimum_height: f32 = if (hunk_controls != null) 26 else 0;
    const line_height = @max(minimum_height, c.text.lineHeight(.{ .size = font_size, .mono = true }) + 4);
    const list = ui.virtualList(c, "draft-diff-list", inline_rows.len, line_height, @max(line_height, height));
    defer list.end();
    const words = prefs.flag(.word_diff_enabled, lang);
    for (inline_rows[list.first..list.stop], list.first..) |pair, index| {
        c.keyInt(index);
        const row = ui.div(c).row().wFull().h(line_height).itemsCenter().clip();
        defer row.end();
        if (pair.header) |hunk| {
            const controls = hunk_controls.?;
            controls.draw(controls.context, c, hunk);
            continue;
        }
        const before = displayLine(pair.old, git != null);
        const after = displayLine(pair.new, git != null);
        if (split or pair.new == null or pair.removed) cell(c, before, after, pair.changed, true, words, font_size);
        if (split or (pair.new != null and !pair.removed)) cell(c, after, before, pair.changed, false, words, font_size);
    }
}

fn displayLine(value: ?[]const u8, git: bool) ?[]const u8 {
    const line = value orelse return null;
    return if (git) std.mem.trimEnd(u8, line, "\r\n") else line;
}

fn hunkRows(a: std.mem.Allocator, aligned: []const Pair) []Pair {
    const out = a.alloc(Pair, 2 * aligned.len) catch @panic("Git hunk rows");
    var old: usize = 0;
    var new: usize = 0;
    var pos: usize = 0;
    var count: usize = 0;
    while (pos < aligned.len) {
        const pair = aligned[pos];
        if (!pair.changed) {
            old += pair.old.?.len;
            new += pair.new.?.len;
            out[count] = pair;
            count += 1;
            pos += 1;
            continue;
        }
        const start = pos;
        const header = count;
        count += 1;
        var span: Hunk = .{ .old_range = .{ .start = old, .end = old }, .new_range = .{ .start = new, .end = new } };
        while (pos < aligned.len and aligned[pos].changed) : (pos += 1) {
            if (aligned[pos].old) |line| old += line.len;
            if (aligned[pos].new) |line| new += line.len;
        }
        span.old_range.end = old;
        span.new_range.end = new;
        out[header] = .{ .changed = true, .header = span };
        @memcpy(out[count..][0 .. pos - start], aligned[start..pos]);
        count += pos - start;
    }
    return out[0..count];
}

fn changedRows(aligned: []Pair) []Pair {
    var count: usize = 0;
    for (aligned) |pair| {
        if (!pair.changed) continue;
        aligned[count] = pair;
        count += 1;
    }
    return aligned[0..count];
}

fn unified(a: std.mem.Allocator, aligned: []const Pair) []const Pair {
    const out = a.alloc(Pair, aligned.len * 2) catch @panic("out of memory");
    var n: usize = 0;
    for (aligned) |pair| {
        if (pair.header == null and pair.changed and pair.old != null and pair.new != null) {
            out[n] = pair;
            out[n].removed = true;
            n += 1;
            out[n] = pair;
        } else out[n] = pair;
        n += 1;
    }
    return out[0..n];
}

fn cell(c: *ui.Context, value: ?[]const u8, other: ?[]const u8, changed: bool, removed: bool, words: bool, font_size: f32) void {
    const fill = if (removed) c.theme.accent_pressed else c.theme.focus;
    const col = ui.div(c).row().wFull().hFull().itemsCenter().clip();
    defer col.end();
    const source = value orelse return;
    if (changed) _ = col.bg(fill.withAlpha(0.14));
    const prefix = if (!changed) "  " else if (removed) "− " else "+ ";
    const text = c.alloc().dupe(u8, source) catch @panic("out of memory");
    const opts: ui.TextOptions = .{ .mono = true, .size = font_size, .truncate = true };
    ui.text(c, prefix, opts);
    if (words and changed and other != null) {
        const span = different(text, other.?);
        ui.text(c, text[0..span[0]], opts);
        var emphasized = opts;
        emphasized.weight = .bold;
        ui.text(c, text[span[0]..span[1]], emphasized);
        ui.text(c, text[span[1]..], opts);
    } else ui.text(c, text, opts);
}

fn different(text: []const u8, other: []const u8) [2]usize {
    var start: usize = 0;
    while (start < @min(text.len, other.len) and text[start] == other[start]) start += 1;
    while (start > 0 and start < text.len and text[start] & 0xc0 == 0x80) start -= 1;
    var end = text.len;
    var peer = other.len;
    while (end > start and peer > start and text[end - 1] == other[peer - 1]) {
        end -= 1;
        peer -= 1;
    }
    while (end < text.len and text[end] & 0xc0 == 0x80) end += 1;
    return .{ start, end };
}

test "comparison aligns an insertion and highlights complete UTF-8 characters" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const diff = rows(arena.allocator(), &.{ "a", "b" }, &.{ "a", "inserted", "b" });
    try t.expectEqual(@as(usize, 3), diff.len);
    try t.expect(diff[1].old == null and diff[1].changed and !diff[2].changed);
    try t.expectEqual([2]usize{ 1, 5 }, different("a😀b", "a😃b"));
    const Fixture = struct {
        fn draw(_: *const @This(), c: *ui.Context) void {
            const pane = ui.div(c).row().wFull().h(100);
            defer pane.end();
            const region = ui.div(c).w(0).grow(1);
            defer region.end();
            var prefs: E.Settings = .{};
            prefs.global[@backingInt(E.Id.git_file_diff_show_full_file)] = .{ .flag = false };
            prefs.global[@backingInt(E.Id.diff_view_style)] = .{ .choice = @backingInt(Style.unified) };
            @import("editor_diff.zig").draw(c, &.{ "old", "unchanged draft line" }, "replacement\nunchanged draft line", &prefs, null, 80, 14);
        }
    };
    var fixture: Fixture = .{};
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 500, .h = 160 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&fixture, Fixture.draw));
    try tester.expectText("unchanged draft line");
    const line = try tester.node("replacement");
    try t.expect(line.rect.w >= tester.ctx.text.width("replacement", line.content.text.style));
}
