//! Converts an LF-normalized editor buffer into bounded bytes for disk.
const std = @import("std");
const settings = @import("autocode_settings_contract");
const max_bytes = @import("autocode_project").editor_file.max_bytes;
const Allocator = std.mem.Allocator;

const bom_bytes = "\xef\xbb\xbf";

/// Encodes LF-normalized editor text for a save operation.
///
/// `existing_eol` distinguishes an existing file from a new file. Prefer and
/// detect preserve the established ending; for new files prefer selects its
/// requested ending and detect defaults to LF. Enforce always selects its
/// requested ending.
pub fn encode(
    gpa: Allocator,
    text: []const u8,
    bom: bool,
    original_crlf: bool,
    existing_eol: bool,
    prefs: *const settings.editor.Settings,
    lang: ?[]const u8,
) ![]u8 {
    if (!std.unicode.utf8ValidateSlice(text) or std.mem.indexOfScalar(u8, text, 0) != null)
        return error.InvalidUtf8;

    const remove_trailing = prefs.flag(.remove_trailing_whitespace_on_save, lang);
    const ensure_final = prefs.flag(.ensure_final_newline_on_save, lang);
    const ending = prefs.choice(settings.editor.LineEnding, .line_ending, lang);
    const crlf = switch (ending) {
        .enforce_lf => false,
        .enforce_crlf => true,
        .prefer_lf, .prefer_crlf, .detect => if (existing_eol) original_crlf else ending == .prefer_crlf,
    };

    var end = text.len;
    if (ensure_final) while (end > 0 and std.ascii.isWhitespace(text[end - 1])) {
        end -= 1;
    };
    const final = ensure_final and (end != 0 or std.mem.indexOfScalar(u8, text, '\n') != null or
        (if (remove_trailing) std.mem.trimEnd(u8, text, " \t").len else text.len) != 0);
    const eol = if (crlf) "\r\n" else "\n";
    const prefix = if (bom) bom_bytes else "";
    const size = format(null, text[0..end], prefix, eol, remove_trailing, final);
    if (size > max_bytes) return error.TooLarge;
    const out = try gpa.alloc(u8, size);
    _ = format(out, text[0..end], prefix, eol, remove_trailing, final);
    return out;
}

fn format(out: ?[]u8, text: []const u8, prefix: []const u8, eol: []const u8, trim: bool, final: bool) usize {
    var pos: usize = 0;
    emit(out, &pos, prefix);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        emit(out, &pos, if (trim) std.mem.trimEnd(u8, line, " \t") else line);
        if (lines.peek() != null or final) emit(out, &pos, eol);
    }
    return pos;
}

fn emit(out: ?[]u8, pos: *usize, src: []const u8) void {
    if (out) |buf| @memcpy(buf[pos.*..][0..src.len], src);
    pos.* += src.len;
}

test "save formatting trims trailing whitespace and extra final newlines" {
    const t = std.testing;
    const prefs: settings.editor.Settings = .{};
    const got = try encode(t.allocator, "one \t\n\ntwo\n\n", false, false, true, &prefs, null);
    defer t.allocator.free(got);
    try t.expectEqualStrings("one\n\ntwo\n", got);
}

test "save formatting preserves an empty file and adds BOM" {
    const t = std.testing;
    const prefs: settings.editor.Settings = .{};
    const got = try encode(t.allocator, "", true, false, false, &prefs, null);
    defer t.allocator.free(got);
    try t.expectEqualStrings(bom_bytes, got);
}

test "prefer preserves existing endings and chooses them for new files" {
    const t = std.testing;
    var prefs: settings.editor.Settings = .{};
    prefs.global[@backingInt(settings.editor.Id.line_ending)] = .{ .choice = @backingInt(settings.editor.LineEnding.prefer_crlf) };
    const old = try encode(t.allocator, "one\ntwo", false, false, true, &prefs, null);
    defer t.allocator.free(old);
    try t.expectEqualStrings("one\ntwo\n", old);
    const fresh = try encode(t.allocator, "one\ntwo", false, false, false, &prefs, null);
    defer t.allocator.free(fresh);
    try t.expectEqualStrings("one\r\ntwo\r\n", fresh);
}

test "enforce overrides an existing ending" {
    const t = std.testing;
    var prefs: settings.editor.Settings = .{};
    prefs.global[@backingInt(settings.editor.Id.line_ending)] = .{ .choice = @backingInt(settings.editor.LineEnding.enforce_lf) };
    const got = try encode(t.allocator, "one\ntwo", false, true, true, &prefs, null);
    defer t.allocator.free(got);
    try t.expectEqualStrings("one\ntwo\n", got);
}
