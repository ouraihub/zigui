//! Tree-sitter highlights from the active package's query, using only built-in grammars.
const std = @import("std");
const c = @import("syntax_c");
const predicates = @import("predicates.zig");
const spans = @import("spans.zig");
const Budget = @import("budget.zig").Budget;
const Allocator = std.mem.Allocator;

pub const Grammar = enum {
    ini,
    zig,
    c,
    cpp,
    csharp,
    python,
    typescript,
    tsx,
    css,
    svelte,
    astro,
    go,
    javascript,
};
pub const search = @import("search.zig");
pub const Span = spans.Span;
pub const Error = predicates.CompileError || predicates.MatchError || error{
    QueryTooLarge,
    QueryTooDeep,
    QuerySyntax,
    QueryNodeType,
    QueryField,
    QueryCapture,
    QueryStructure,
    IncompatibleGrammar,
    TextTooLarge,
    InvalidUtf8,
    ParseFailed,
    MatchLimit,
};

const max_query_bytes = 32 * 1024;
const max_query_depth = 64;
const max_text_bytes = 1024 * 1024;
const max_matches = 64 * 1024;
const max_captures = 64 * 1024;

pub const Query = struct {
    language: *const c.TSLanguage,
    native: *c.TSQuery,
    patterns: []predicates.Pattern,
    filters: []predicates.Predicate,
    scopes: [][]const u8,

    pub fn compile(gpa: Allocator, grammar: Grammar, source: []const u8) Error!Query {
        try checkQuerySource(source);
        const language = switch (grammar) {
            .ini => c.tree_sitter_ini() orelse return error.IncompatibleGrammar,
            .zig => c.tree_sitter_zig() orelse return error.IncompatibleGrammar,
            .c => c.tree_sitter_c() orelse return error.IncompatibleGrammar,
            .cpp => c.tree_sitter_cpp() orelse return error.IncompatibleGrammar,
            .csharp => c.tree_sitter_c_sharp() orelse return error.IncompatibleGrammar,
            .python => c.tree_sitter_python() orelse return error.IncompatibleGrammar,
            .typescript => c.tree_sitter_typescript() orelse return error.IncompatibleGrammar,
            .tsx => c.tree_sitter_tsx() orelse return error.IncompatibleGrammar,
            .css => c.tree_sitter_css() orelse return error.IncompatibleGrammar,
            .svelte => c.tree_sitter_svelte() orelse return error.IncompatibleGrammar,
            .astro => c.tree_sitter_astro() orelse return error.IncompatibleGrammar,
            .go, .javascript => return error.IncompatibleGrammar,
        };
        var kind: c.TSQueryError = c.TSQueryErrorNone;
        var offset: u32 = 0;
        const native = c.ts_query_new(language, source.ptr, @intCast(source.len), &offset, &kind) orelse
            return switch (kind) {
                c.TSQueryErrorNodeType => error.QueryNodeType,
                c.TSQueryErrorField => error.QueryField,
                c.TSQueryErrorCapture => error.QueryCapture,
                c.TSQueryErrorStructure => error.QueryStructure,
                c.TSQueryErrorLanguage => error.IncompatibleGrammar,
                else => error.QuerySyntax,
            };
        errdefer c.ts_query_delete(native);
        const patterns = try gpa.alloc(predicates.Pattern, c.ts_query_pattern_count(native));
        errdefer gpa.free(patterns);
        const scopes = try gpa.alloc([]const u8, c.ts_query_capture_count(native));
        errdefer gpa.free(scopes);
        for (scopes, 0..) |*scope, id| {
            var len: u32 = 0;
            const name = c.ts_query_capture_name_for_id(native, @intCast(id), &len);
            scope.* = name[0..len];
        }
        return .{
            .language = language,
            .native = native,
            .patterns = patterns,
            .filters = try predicates.compile(gpa, native, patterns),
            .scopes = scopes,
        };
    }

    pub fn deinit(query: Query, gpa: Allocator) void {
        for (query.filters) |filter| filter.deinit();
        gpa.free(query.filters);
        gpa.free(query.patterns);
        gpa.free(query.scopes);
        c.ts_query_delete(query.native);
    }

    /// Caller owns the slice; scope names stay valid while this Query is alive.
    /// The offsets are half-open UTF-8 byte ranges. Failures return no partial spans.
    pub fn highlight(query: Query, gpa: Allocator, io: std.Io, text: []const u8) Error![]Span {
        if (text.len > max_text_bytes) return error.TextTooLarge;
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        if (text.len == 0 or query.scopes.len == 0) return &.{};
        var budget = Budget.start(io);
        const tree = try parse(query.language, text, &budget);
        defer c.ts_tree_delete(tree);
        const cursor = c.ts_query_cursor_new() orelse return error.OutOfMemory;
        defer c.ts_query_cursor_delete(cursor);
        c.ts_query_cursor_set_match_limit(cursor, 1024);
        const options: c.TSQueryCursorOptions = .{
            .payload = &budget,
            .progress_callback = queryProgress,
        };
        c.ts_query_cursor_exec_with_options(cursor, query.native, c.ts_tree_root_node(tree), &options);
        var captures: std.ArrayList(spans.Capture) = .empty;
        defer captures.deinit(gpa);
        var matcher: predicates.Matcher = .{ .query = query.native, .text = text, .budget = &budget };
        defer matcher.deinit();
        var match: c.TSQueryMatch = undefined;
        var count: usize = 0;
        while (c.ts_query_cursor_next_match(cursor, &match)) {
            if (count == max_matches or c.ts_query_cursor_did_exceed_match_limit(cursor))
                return error.MatchLimit;
            count += 1;
            if (budget.tick()) return error.Timeout;
            if (match.capture_count == 0) continue;
            const pattern = query.patterns[match.pattern_index];
            const items = match.captures[0..match.capture_count];
            if (!try matcher.accepts(query.filters[pattern.start..pattern.end], items)) continue;
            for (items) |cap| {
                if (budget.tick()) return error.Timeout;
                const start = c.ts_node_start_byte(cap.node);
                const end = c.ts_node_end_byte(cap.node);
                if (start >= end or end > text.len) continue;
                if ((text[start] & 0xc0) == 0x80 or
                    (end < text.len and (text[end] & 0xc0) == 0x80)) continue;
                if (captures.items.len == max_captures) return error.MatchLimit;
                try captures.append(gpa, .{
                    .start = start,
                    .end = end,
                    .scope_id = cap.index,
                    .pattern = match.pattern_index,
                    .priority = pattern.priority,
                });
            }
        }
        if (budget.expired()) return error.Timeout;
        if (c.ts_query_cursor_did_exceed_match_limit(cursor)) return error.MatchLimit;
        return spans.flatten(gpa, &budget, captures.items, query.scopes);
    }
};

fn checkQuerySource(source: []const u8) Error!void {
    if (source.len > max_query_bytes) return error.QueryTooLarge;
    if (!std.unicode.utf8ValidateSlice(source)) return error.InvalidUtf8;
    if (std.mem.indexOfScalar(u8, source, 0) != null) return error.QuerySyntax;
    // Tree-sitter parses nested patterns recursively. Bound the depth before entering C.
    var depth: usize = 0;
    var mode: enum { syntax, quoted, escaped, comment } = .syntax;
    for (source) |byte| switch (mode) {
        .comment => if (byte == '\n') {
            mode = .syntax;
        },
        .escaped => mode = .quoted,
        .quoted => switch (byte) {
            '"' => mode = .syntax,
            '\\' => mode = .escaped,
            else => {},
        },
        .syntax => switch (byte) {
            ';' => mode = .comment,
            '"' => mode = .quoted,
            '(', '[' => {
                depth += 1;
                if (depth > max_query_depth) return error.QueryTooDeep;
            },
            ')', ']' => {
                if (depth == 0) return error.QuerySyntax;
                depth -= 1;
            },
            else => {},
        },
    };
    if (depth != 0 or mode == .quoted or mode == .escaped) return error.QuerySyntax;
}

fn parse(language: *const c.TSLanguage, text: []const u8, budget: *Budget) Error!*c.TSTree {
    const parser = c.ts_parser_new() orelse return error.OutOfMemory;
    defer c.ts_parser_delete(parser);
    if (!c.ts_parser_set_language(parser, language)) return error.IncompatibleGrammar;
    const input: c.TSInput = .{
        .payload = @ptrCast(@constCast(&text)),
        .read = read,
        .encoding = c.TSInputEncodingUTF8,
        .decode = null,
    };
    const tree = c.ts_parser_parse_with_options(parser, null, input, .{
        .payload = budget,
        .progress_callback = parseProgress,
    }) orelse return if (budget.expired()) error.Timeout else error.ParseFailed;
    errdefer c.ts_tree_delete(tree);
    if (budget.expired()) return error.Timeout;
    return tree;
}

fn read(payload: ?*anyopaque, offset: u32, _: c.TSPoint, len: [*c]u32) callconv(.c) [*c]const u8 {
    const text: *const []const u8 = @ptrCast(@alignCast(payload.?));
    if (offset >= text.*.len) {
        len[0] = 0;
        return "";
    }
    len[0] = @intCast(text.*.len - offset);
    return text.*.ptr + offset;
}

fn parseProgress(state: [*c]c.TSParseState) callconv(.c) bool {
    const budget: *const Budget = @ptrCast(@alignCast(state[0].payload.?));
    return budget.expired();
}

fn queryProgress(state: [*c]c.TSQueryCursorState) callconv(.c) bool {
    const budget: *const Budget = @ptrCast(@alignCast(state[0].payload.?));
    return budget.expired();
}

test "predicates filter whole matches and priority resolves overlaps" {
    const gpa = std.testing.allocator;
    const source =
        \\(identifier) @original.name
        \\((identifier) @type.name (#match? @type.name "^\\p{Lu}+$"))
        \\((identifier) @special.name (#any-of? @special.name "ALL" "_"))
        \\((identifier) @primary.name (#eq? @primary.name "ALL") (#set! "priority" 120))
        \\((identifier) @last.name (#eq? @last.name "Other"))
        \\((identifier) @no.match (#match? @no.match "^none$"))
    ;
    // Zig's multiline strings preserve backslashes; the query language consumes one.
    const query = try Query.compile(gpa, .zig, source);
    defer query.deinit(gpa);
    const text = "// café\nconst ALL = Y; const Other = _; const plain = 0;";
    const result = try query.highlight(gpa, std.testing.io, text);
    defer gpa.free(result);
    const words = [_][]const u8{ "ALL", "Y", "Other", "_", "plain" };
    const scopes = [_][]const u8{ "primary.name", "type.name", "last.name", "special.name", "original.name" };
    try std.testing.expectEqual(words.len, result.len);
    for (result, words, scopes) |span, word, scope| {
        try std.testing.expectEqualStrings(word, text[span.start..span.end]);
        try std.testing.expectEqualStrings(scope, span.scope);
    }
}

test "query compilation rejects invalid nodes and predicate forms" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.QueryNodeType, Query.compile(gpa, .zig, "(not_a_zig_node) @x"));
    try std.testing.expectError(error.UnsupportedPredicate, Query.compile(gpa, .zig, "((identifier) @x (#other? @x))"));
    try std.testing.expectError(error.InvalidPredicate, Query.compile(gpa, .zig, "((identifier) @x (#set! priority \"bad\"))"));
    try std.testing.expectError(error.InvalidRegex, Query.compile(gpa, .zig, "((identifier) @x (#match? @x \"[\"))"));
}

test "oversized regex is a typed compile failure" {
    const large: [4097]u8 = @splat('a');
    const form = "((identifier) @x (#match? @x \"" ++ large ++ "\"))";
    try std.testing.expectError(error.RegexLimit, Query.compile(std.testing.allocator, .zig, form));
}

test {
    _ = spans;
    _ = search;
}
