//! Bounded TOML subset parser for configuration and manifest files. Produces
//! `std.json.Value` trees owned by an arena, so callers reuse one value model for JSON and TOML.
//! Supported: comments, bare/quoted/dotted keys, tables, arrays of tables, basic and literal
//! strings, integers, booleans, arrays and inline tables. Rejected with `error.InvalidToml`:
//! multi-line strings, floats, dates and times, and duplicate keys or tables.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

/// Malformed or unsupported syntax, or allocation failure.
pub const Error = Allocator.Error || error{InvalidToml};

/// Returns the root table. Keys and strings are copied into `arena`; `source` is not retained.
pub fn parse(arena: Allocator, source: []const u8) Error!Value {
    const bom = "\xef\xbb\xbf";
    const text = if (std.mem.startsWith(u8, source, bom)) source[bom.len..] else source;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidToml;
    var p: Parser = .{ .arena = arena, .src = text };
    return p.document();
}

const Parser = struct {
    arena: Allocator,
    src: []const u8,
    i: usize = 0,

    fn document(p: *Parser) Error!Value {
        var root: Value = .{ .object = .empty };
        // Points into `root`; recomputed at every header, so parent growth cannot strand it.
        var current: *ObjectMap = &root.object;
        var headers: std.StringHashMapUnmanaged(void) = .empty;
        while (true) {
            p.skipBlank(true);
            if (p.i == p.src.len) return root;
            if (p.src[p.i] == '[') {
                const many = p.peek(1) == '[';
                p.i += if (many) 2 else 1;
                p.skipBlank(false);
                const path = try p.keyPath();
                if (!p.eat(']') or (many and !p.eat(']'))) return error.InvalidToml;
                current = try p.header(&root.object, path, many, &headers);
            } else {
                const path = try p.keyPath();
                if (!p.eat('=')) return error.InvalidToml;
                p.skipBlank(false);
                try p.insert(current, path, try p.value());
            }
            try p.endLine();
        }
    }

    fn header(
        p: *Parser,
        root: *ObjectMap,
        path: []const []const u8,
        many: bool,
        seen: *std.StringHashMapUnmanaged(void),
    ) Error!*ObjectMap {
        var table = root;
        for (path[0 .. path.len - 1]) |name| table = try p.child(table, name);
        const last = path[path.len - 1];
        if (!many) {
            const joined = try std.mem.join(p.arena, "\x1f", path);
            if ((try seen.getOrPut(p.arena, joined)).found_existing) return error.InvalidToml;
            return p.child(table, last);
        }
        const item = try table.getOrPut(p.arena, last);
        if (!item.found_existing) item.value_ptr.* = .{ .array = .init(p.arena) };
        if (item.value_ptr.* != .array) return error.InvalidToml;
        const list = &item.value_ptr.array;
        try list.append(.{ .object = .empty });
        return &list.items[list.items.len - 1].object;
    }

    /// The table at `name`, created when absent; an array of tables yields its last element.
    fn child(p: *Parser, table: *ObjectMap, name: []const u8) Error!*ObjectMap {
        const item = try table.getOrPut(p.arena, name);
        if (!item.found_existing) item.value_ptr.* = .{ .object = .empty };
        switch (item.value_ptr.*) {
            .object => |*object| return object,
            .array => |*list| {
                if (list.items.len == 0) return error.InvalidToml;
                const last = &list.items[list.items.len - 1];
                return if (last.* == .object) &last.object else error.InvalidToml;
            },
            else => return error.InvalidToml,
        }
    }

    fn insert(p: *Parser, table: *ObjectMap, path: []const []const u8, entry: Value) Error!void {
        var target = table;
        for (path[0 .. path.len - 1]) |name| target = try p.child(target, name);
        const item = try target.getOrPut(p.arena, path[path.len - 1]);
        if (item.found_existing) return error.InvalidToml;
        item.value_ptr.* = entry;
    }

    fn keyPath(p: *Parser) Error![]const []const u8 {
        var keys: std.ArrayList([]const u8) = .empty;
        while (true) {
            try keys.append(p.arena, try p.key());
            p.skipBlank(false);
            if (!p.eat('.')) return keys.items;
            p.skipBlank(false);
        }
    }

    fn key(p: *Parser) Error![]const u8 {
        if (p.i < p.src.len and (p.src[p.i] == '"' or p.src[p.i] == '\'')) return p.string();
        const start = p.i;
        while (p.i < p.src.len and bareKey(p.src[p.i])) p.i += 1;
        if (p.i == start) return error.InvalidToml;
        return p.arena.dupe(u8, p.src[start..p.i]);
    }

    fn value(p: *Parser) Error!Value {
        if (p.i == p.src.len) return error.InvalidToml;
        switch (p.src[p.i]) {
            '"', '\'' => return .{ .string = try p.string() },
            '[' => return p.array(),
            '{' => return p.inlineTable(),
            else => {},
        }
        if (p.word("true")) return .{ .bool = true };
        if (p.word("false")) return .{ .bool = false };
        return p.integer();
    }

    fn word(p: *Parser, literal: []const u8) bool {
        if (!std.mem.startsWith(u8, p.src[p.i..], literal)) return false;
        const end = p.i + literal.len;
        if (end < p.src.len and bareKey(p.src[end])) return false;
        p.i = end;
        return true;
    }

    fn integer(p: *Parser) Error!Value {
        var digits: [24]u8 = undefined;
        var len: usize = 0;
        if (p.src[p.i] == '+' or p.src[p.i] == '-') {
            digits[0] = p.src[p.i];
            len = 1;
            p.i += 1;
        }
        const first = p.i;
        while (p.i < p.src.len and (std.ascii.isDigit(p.src[p.i]) or p.src[p.i] == '_')) {
            if (p.src[p.i] != '_') {
                if (len == digits.len) return error.InvalidToml;
                digits[len] = p.src[p.i];
                len += 1;
            }
            p.i += 1;
        }
        const text = p.src[first..p.i];
        if (text.len == 0 or text[0] == '_' or text[text.len - 1] == '_' or
            std.mem.indexOf(u8, text, "__") != null or
            (text.len > 1 and text[0] == '0')) return error.InvalidToml;
        if (p.i < p.src.len and bareKey(p.src[p.i])) return error.InvalidToml;
        return .{ .integer = std.fmt.parseInt(i64, digits[0..len], 10) catch
            return error.InvalidToml };
    }

    fn string(p: *Parser) Error![]const u8 {
        const quote = p.src[p.i];
        const triple: []const u8 = if (quote == '"') "\"\"\"" else "'''";
        if (std.mem.startsWith(u8, p.src[p.i..], triple)) return error.InvalidToml;
        p.i += 1;
        var out: std.ArrayList(u8) = .empty;
        while (p.i < p.src.len) {
            const ch = p.src[p.i];
            p.i += 1;
            if (ch == quote) return out.items;
            if ((ch < 0x20 and ch != '\t') or ch == 0x7f) return error.InvalidToml;
            if (ch != '\\' or quote == '\'') {
                try out.append(p.arena, ch);
                continue;
            }
            if (p.i == p.src.len) return error.InvalidToml;
            const escape = p.src[p.i];
            p.i += 1;
            const simple: ?u8 = switch (escape) {
                'b' => 8,
                't' => '\t',
                'n' => '\n',
                'f' => 12,
                'r' => '\r',
                '"' => '"',
                '\\' => '\\',
                else => null,
            };
            if (simple) |byte| {
                try out.append(p.arena, byte);
                continue;
            }
            const width: usize = switch (escape) {
                'u' => 4,
                'U' => 8,
                else => return error.InvalidToml,
            };
            if (p.src.len - p.i < width) return error.InvalidToml;
            const code = std.fmt.parseInt(u21, p.src[p.i..][0..width], 16) catch
                return error.InvalidToml;
            p.i += width;
            var buffer: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(code, &buffer) catch return error.InvalidToml;
            try out.appendSlice(p.arena, buffer[0..n]);
        }
        return error.InvalidToml;
    }

    fn array(p: *Parser) Error!Value {
        p.i += 1;
        var items: std.json.Array = .init(p.arena);
        while (true) {
            p.skipBlank(true);
            if (p.eat(']')) return .{ .array = items };
            try items.append(try p.value());
            p.skipBlank(true);
            if (p.eat(']')) return .{ .array = items };
            if (!p.eat(',')) return error.InvalidToml;
        }
    }

    fn inlineTable(p: *Parser) Error!Value {
        p.i += 1;
        var result: Value = .{ .object = .empty };
        p.skipBlank(false);
        if (p.eat('}')) return result;
        while (true) {
            p.skipBlank(false);
            const path = try p.keyPath();
            if (!p.eat('=')) return error.InvalidToml;
            p.skipBlank(false);
            try p.insert(&result.object, path, try p.value());
            p.skipBlank(false);
            if (p.eat('}')) return result;
            if (!p.eat(',')) return error.InvalidToml;
        }
    }

    /// Skips spaces and tabs; with `lines`, also newlines and comments.
    fn skipBlank(p: *Parser, lines: bool) void {
        while (p.i < p.src.len) switch (p.src[p.i]) {
            ' ', '\t' => p.i += 1,
            '\n' => if (lines) {
                p.i += 1;
            } else return,
            '\r' => if (lines and p.peek(1) == '\n') {
                p.i += 2;
            } else return,
            '#' => if (lines) p.skipComment() else return,
            else => return,
        };
    }

    fn endLine(p: *Parser) Error!void {
        p.skipBlank(false);
        if (p.i < p.src.len and p.src[p.i] == '#') p.skipComment();
        if (p.i == p.src.len or p.eat('\n')) return;
        if (p.src[p.i] == '\r' and p.peek(1) == '\n') {
            p.i += 2;
            return;
        }
        return error.InvalidToml;
    }

    fn skipComment(p: *Parser) void {
        while (p.i < p.src.len and p.src[p.i] != '\n' and p.src[p.i] != '\r') p.i += 1;
    }

    fn eat(p: *Parser, ch: u8) bool {
        if (p.i == p.src.len or p.src[p.i] != ch) return false;
        p.i += 1;
        return true;
    }

    fn peek(p: *const Parser, offset: usize) u8 {
        return if (p.i + offset < p.src.len) p.src[p.i + offset] else 0;
    }
};

fn bareKey(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-';
}
