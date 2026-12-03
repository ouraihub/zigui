//! Forma-Pipe 词法分析。行号、续行、注释和错误文字与参照引擎一致。

const std = @import("std");
const forma_mesh = @import("zigui_forma_mesh");
const forma_scene = @import("zigui_forma_scene");

const Allocator = std.mem.Allocator;
const Diagnostic = forma_scene.Diagnostic;
const decimal = forma_mesh.decimal;

pub const Tag = enum {
    ident,
    num,
    str,
    lparen,
    rparen,
    lbracket,
    rbracket,
    comma,
    eq,
    pipe,
    plus,
    minus,
    star,
    slash,
    newline,
    eof,
};

/// 一个词。`text` 借用源码（标识符和字符串内容，字符串不含引号、不处理转义）。
pub const Token = struct {
    tag: Tag,
    line: usize,
    num: f64 = 0,
    text: []const u8 = "",

    pub fn eqlTag(self: Token, t: Tag) bool {
        return self.tag == t;
    }

    /// 按参照引擎的调试格式写出，如 `Ident("box")`、`Num(3.0)`、`RParen`。
    pub fn format(self: Token, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.tag) {
            .ident => try writeQuoted(w, "Ident", self.text),
            .str => try writeQuoted(w, "Str", self.text),
            .num => try w.print("Num({f})", .{decimal.debug(self.num)}),
            else => try w.writeAll(tagName(self.tag)),
        }
    }
};

pub fn tagName(t: Tag) []const u8 {
    return switch (t) {
        .ident => "Ident",
        .num => "Num",
        .str => "Str",
        .lparen => "LParen",
        .rparen => "RParen",
        .lbracket => "LBracket",
        .rbracket => "RBracket",
        .comma => "Comma",
        .eq => "Eq",
        .pipe => "Pipe",
        .plus => "Plus",
        .minus => "Minus",
        .star => "Star",
        .slash => "Slash",
        .newline => "Newline",
        .eof => "Eof",
    };
}

fn writeQuoted(w: *std.Io.Writer, name: []const u8, s: []const u8) std.Io.Writer.Error!void {
    try w.print("{s}(\"", .{name});
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0 => try w.writeAll("\\0"),
        1...8, 11, 12, 14...31, 127 => try w.print("\\u{{{x}}}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeAll("\")");
}

pub const Error = error{Syntax} || Allocator.Error;

/// 切分 `src`（必须是合法 UTF-8）。结果归调用方所有，末尾总有一个 `eof`。
pub fn tokenize(gpa: Allocator, src: []const u8, diag: *Diagnostic) Error![]Token {
    var out: std.ArrayList(Token) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    var line: usize = 1;
    var depth: i32 = 0;
    while (i < src.len) {
        const c = src[i];
        if (c == ' ' or c == '\t' or c == '\r') {
            i += 1;
            continue;
        }
        if (c == '\\' and i + 1 < src.len and src[i + 1] == '\n') {
            i += 2;
            line += 1;
            continue;
        }
        if (c == '#') {
            while (i < src.len and src[i] != '\n') i += 1;
            continue;
        }
        if (c == '\n') {
            line += 1;
            i += 1;
            if (depth == 0 and !nextIsPipe(src, i)) {
                try out.append(gpa, .{ .tag = .newline, .line = line });
            }
            continue;
        }
        const single: ?Tag = switch (c) {
            '(' => .lparen,
            ')' => .rparen,
            '[' => .lbracket,
            ']' => .rbracket,
            ',' => .comma,
            '=' => .eq,
            '|' => .pipe,
            '+' => .plus,
            '-' => .minus,
            '*' => .star,
            '/' => .slash,
            ';' => .newline,
            else => null,
        };
        if (single) |t| {
            switch (t) {
                .lparen, .lbracket => depth += 1,
                .rparen, .rbracket => depth -= 1,
                else => {},
            }
            try out.append(gpa, .{ .tag = t, .line = line });
            i += 1;
            continue;
        }
        if (c == '"' or c == '\'') {
            const start = i + 1;
            const end = std.mem.findScalarPos(u8, src, start, c) orelse {
                try diag.set(gpa, "line {d}: unterminated string literal", .{line});
                return error.Syntax;
            };
            try out.append(gpa, .{ .tag = .str, .line = line, .text = src[start..end] });
            i = end + 1;
            continue;
        }
        const starts_fraction = c == '.' and i + 1 < src.len and std.ascii.isDigit(src[i + 1]);
        if (std.ascii.isDigit(c) or starts_fraction) {
            const start = i;
            while (i < src.len) : (i += 1) {
                const d = src[i];
                const sign_after_e = (d == '+' or d == '-') and i > start and
                    (src[i - 1] == 'e' or src[i - 1] == 'E');
                if (!std.ascii.isDigit(d) and d != '.' and d != 'e' and d != 'E' and !sign_after_e)
                    break;
            }
            const s = src[start..i];
            const v = std.fmt.parseFloat(f64, s) catch {
                try diag.set(gpa, "line {d}: invalid number '{s}'", .{ line, s });
                return error.Syntax;
            };
            try out.append(gpa, .{ .tag = .num, .line = line, .num = v });
            continue;
        }
        if (std.ascii.isAlphabetic(c) or c == '_') {
            const start = i;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_')) i += 1;
            try out.append(gpa, .{ .tag = .ident, .line = line, .text = src[start..i] });
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
        const unexpected = src[i..@min(src.len, i + n)];
        try diag.set(gpa, "line {d}: unexpected character '{s}'", .{ line, unexpected });
        return error.Syntax;
    }
    try out.append(gpa, .{ .tag = .eof, .line = line });
    return out.toOwnedSlice(gpa);
}

/// 换行后跳过空白、空行和注释，下一个字符是 `|` 时续接上一行的管道。
fn nextIsPipe(src: []const u8, from: usize) bool {
    var k = from;
    while (k < src.len) {
        switch (src[k]) {
            ' ', '\t', '\r', '\n' => k += 1,
            '#' => while (k < src.len and src[k] != '\n') {
                k += 1;
            },
            else => break,
        }
    }
    return k < src.len and src[k] == '|';
}

const testing = std.testing;

test "newline before a pipe continues the pipeline; comments and ; behave like the reference" {
    const gpa = testing.allocator;
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    const toks = try tokenize(gpa, "a = box(1)\n  # note\n  | move(1)\nb = 2; c = 1e-3", &diag);
    defer gpa.free(toks);
    var tags: [32]Tag = undefined;
    for (toks, 0..) |t, i| tags[i] = t.tag;
    try testing.expectEqualSlices(Tag, &.{
        .ident,   .eq,    .ident, .lparen, .num,     .rparen, .pipe, .ident, .lparen, .num, .rparen,
        .newline, .ident, .eq,    .num,    .newline, .ident,  .eq,   .num,   .eof,
    }, tags[0..toks.len]);
    try testing.expectEqual(@as(usize, 4), toks[12].line);
    try testing.expectEqual(@as(f64, 1e-3), toks[18].num);
}

test "token debug text and lexer errors match the reference" {
    const gpa = testing.allocator;
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    var buf: [64]u8 = undefined;
    const num: Token = .{ .tag = .num, .line = 1, .num = 3 };
    const str: Token = .{ .tag = .str, .line = 1, .text = "q\nz" };
    try testing.expectEqualStrings("Num(3.0)", try std.fmt.bufPrint(&buf, "{f}", .{num}));
    try testing.expectEqualStrings("Str(\"q\\nz\")", try std.fmt.bufPrint(&buf, "{f}", .{str}));
    try testing.expectError(error.Syntax, tokenize(gpa, "x = 1.2.3", &diag));
    try testing.expectEqualStrings("line 1: invalid number '1.2.3'", diag.message);
    try testing.expectError(error.Syntax, tokenize(gpa, "x = \"abc", &diag));
    try testing.expectEqualStrings("line 1: unterminated string literal", diag.message);
    try testing.expectError(error.Syntax, tokenize(gpa, "x é", &diag));
    try testing.expectEqualStrings("line 1: unexpected character 'é'", diag.message);
}
