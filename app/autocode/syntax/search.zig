//! Shared, bounded UTF-8 line matcher for document and project searches.
const std = @import("std");
const c = @import("syntax_c");
const regex = @import("regex.zig");

pub const Range = regex.Range;
pub const max_query_bytes = 256;
pub const Options = struct {
    whole_word: bool = false,
    case_sensitive: bool = false,
    smartcase: bool = false,
    regex: bool = false,
};
pub const Error = regex.CompileError || regex.MatchError || error{ InvalidUtf8, TooLarge, Canceled };
const Cancel = ?*const std.atomic.Value(bool);

pub const Matcher = struct {
    code: regex.Code,
    native: regex.Matcher,
    cancel: Cancel,

    pub fn init(query: []const u8, options: Options, cancel: Cancel) Error!Matcher {
        if (query.len > max_query_bytes) return error.TooLarge;
        if (!std.unicode.utf8ValidateSlice(query) or std.mem.indexOfScalar(u8, query, 0) != null)
            return error.InvalidUtf8;
        var compiler: regex.Compiler = .{};
        defer compiler.deinit();
        const native = try regex.Matcher.initWithCallout(callout, null);
        errdefer native.deinit();
        var sensitive = options.case_sensitive;
        if (options.smartcase) {
            const uppercase = try compiler.compile("\\p{Uppercase}");
            defer regex.free(uppercase);
            sensitive = try native.matches(uppercase, query);
        }
        const caseless: u32 = if (sensitive) 0 else c.PCRE2_CASELESS;
        const regex_flags = caseless | c.PCRE2_UCP | c.PCRE2_NEVER_BACKSLASH_C;
        const code = if (options.whole_word) blk: {
            const boundary = "(?!(?<=\\w)(?=\\w))";
            const start = boundary ++ "(?:";
            const end = ")" ++ boundary;
            var pattern: [start.len + 2 * max_query_bytes + end.len]u8 = undefined;
            @memcpy(pattern[0..start.len], start);
            const at = start.len + if (options.regex) raw: {
                // Check the raw pattern first so unmatched parentheses can't escape the wrapper.
                regex.free(try compiler.compileFlags(query, regex_flags));
                @memcpy(pattern[start.len..][0..query.len], query);
                break :raw query.len;
            } else escapeLiteral(pattern[start.len..], query).len;
            @memcpy(pattern[at..][0..end.len], end);
            break :blk try compiler.compileFlags(pattern[0 .. at + end.len], regex_flags);
        } else try compiler.compileFlags(query, if (options.regex) regex_flags else caseless | c.PCRE2_LITERAL);
        return .{ .code = code, .native = native, .cancel = cancel };
    }

    pub fn deinit(self: Matcher) void {
        self.native.deinit();
        regex.free(self.code);
    }

    /// The subject must be validated UTF-8 and `offset` a scalar boundary.
    pub fn find(self: Matcher, subject: []const u8, offset: usize) Error!?Range {
        var budget: usize = 1_000_000;
        return self.findBounded(subject, offset, &budget);
    }

    /// Share a work budget across calls for a synchronous document search.
    pub fn findBounded(self: Matcher, subject: []const u8, offset: usize, remaining: *usize) Error!?Range {
        if (self.cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
        if (offset > subject.len) return null;
        if (remaining.* == 0) return error.RegexLimit;
        var budget: MatchBudget = .{ .cancel = self.cancel, .remaining = remaining };
        self.native.setCallout(callout, &budget);
        defer self.native.setCallout(callout, null);
        const match = (self.native.find(self.code, subject, offset) catch |err| switch (err) {
            error.Timeout => if (remaining.* == 0) return error.RegexLimit else return error.Canceled,
            else => return err,
        }) orelse return null;
        // PCRE control verbs must not produce a backwards range.
        if (match.start < offset or match.end < match.start or match.end > subject.len) return error.RegexMatchFailed;
        return match;
    }
};

const MatchBudget = struct {
    cancel: Cancel,
    // PCRE's internal limit restarts at each candidate start. Also cap total backtracking.
    remaining: *usize,
};

fn callout(_: [*c]c.pcre2_callout_block_8, payload: ?*anyopaque) callconv(.c) c_int {
    const budget: *MatchBudget = @ptrCast(@alignCast(payload orelse return 0));
    budget.remaining.* -= 1;
    if (budget.remaining.* == 0) return c.PCRE2_ERROR_CALLOUT;
    if (budget.cancel) |flag| if (flag.load(.acquire)) return c.PCRE2_ERROR_CALLOUT;
    return 0;
}

/// Advance to the next candidate without revisiting an empty match, including at EOL.
pub fn nextOffset(subject: []const u8, match: Range) usize {
    if (match.end > match.start) return match.end;
    if (match.end == subject.len) return subject.len + 1;
    return match.end + (std.unicode.utf8ByteSequenceLength(subject[match.end]) catch unreachable);
}

/// Escape regex metacharacters without splitting a scalar when the destination is full.
pub fn escapeLiteral(out: []u8, text: []const u8) []const u8 {
    var offset: usize = 0;
    var len: usize = 0;
    while (offset < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[offset]) catch unreachable;
        const escape = n == 1 and std.mem.indexOfScalar(u8, "\\.^$|?*+()[]{}", text[offset]) != null;
        if (len + n + @intFromBool(escape) > out.len) break;
        if (escape) {
            out[len] = '\\';
            len += 1;
        }
        @memcpy(out[len..][0..n], text[offset..][0..n]);
        offset += n;
        len += n;
    }
    return out[0..len];
}

test "search matcher handles Unicode smartcase, exact case and whole words" {
    const t = std.testing;
    const whole = try Matcher.init("élan", .{ .whole_word = true, .smartcase = true, .case_sensitive = true }, null);
    defer whole.deinit();
    const line = "préélan élan_ ÉLAN!";
    try t.expectEqual(Range{ .start = 17, .end = 22 }, (try whole.find(line, 0)).?);
    const smart = try Matcher.init("Élan", .{ .smartcase = true }, null);
    defer smart.deinit();
    try t.expectEqual(@as(?Range, null), try smart.find("ÉLAN élan", 0));
    const exact = try Matcher.init("abc", .{ .case_sensitive = true }, null);
    defer exact.deinit();
    try t.expectEqual(@as(?Range, null), try exact.find("ABC", 0));
    const literal = try Matcher.init("a.*?\\E", .{ .whole_word = true, .case_sensitive = true }, null);
    defer literal.deinit();
    try t.expectEqual(Range{ .start = 1, .end = 7 }, (try literal.find("(a.*?\\E)", 0)).?);
}

test "search matcher uses actual regex spans, advances empty matches and detects invalid patterns" {
    const t = std.testing;
    const word = try Matcher.init("él[ae]n|dog", .{ .regex = true, .whole_word = true }, null);
    defer word.deinit();
    try t.expectEqual(Range{ .start = 9, .end = 14 }, (try word.find("hotdog ! ÉLAN", 0)).?);
    const empty = try Matcher.init("(?=.)|$", .{ .regex = true }, null);
    defer empty.deinit();
    const text = "😀";
    const start = (try empty.find(text, 0)).?;
    const end = (try empty.find(text, nextOffset(text, start))).?;
    try t.expectEqual(Range{ .start = 0, .end = 0 }, start);
    try t.expectEqual(Range{ .start = 4, .end = 4 }, end);
    try t.expectEqual(@as(?Range, null), try empty.find(text, nextOffset(text, end)));
    try t.expectError(error.InvalidRegex, Matcher.init("[", .{ .regex = true }, null));
    const canceled: std.atomic.Value(bool) = .init(true);
    const bounded = try Matcher.init("x", .{}, &canceled);
    defer bounded.deinit();
    try t.expectError(error.Canceled, bounded.find("x", 0));
}
