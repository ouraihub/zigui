//! Literal Markdown fences have no host grammar or query snapshot. Emit the same ordered
//! UTF-8 scopes as the editor, without compiling queries, reading files or requiring std.Io.
const std = @import("std");
const Span = @import("autocode_settings_contract").HighlightSpan;

const Language = enum {
    zig,
    js,
    python,
    json,
    jsonc,
    c,
    shell,
    sql,
    rust,
    go,
    java,
    ruby,
    config,
};

const languages = std.StaticStringMap(Language).initComptime(.{
    .{ "zig", .zig },        .{ "zon", .zig },
    .{ "js", .js },          .{ "jsx", .js },
    .{ "javascript", .js },  .{ "mjs", .js },
    .{ "ts", .js },          .{ "tsx", .js },
    .{ "typescript", .js },  .{ "node", .js },
    .{ "python", .python },  .{ "py", .python },
    .{ "python3", .python }, .{ "json", .json },
    .{ "jsonc", .jsonc },    .{ "json5", .jsonc },
    .{ "c", .c },            .{ "h", .c },
    .{ "cpp", .c },          .{ "cc", .c },
    .{ "c++", .c },          .{ "hpp", .c },
    .{ "cxx", .c },          .{ "sh", .shell },
    .{ "shell", .shell },    .{ "bash", .shell },
    .{ "zsh", .shell },      .{ "powershell", .shell },
    .{ "pwsh", .shell },     .{ "ps1", .shell },
    .{ "sql", .sql },        .{ "sqlite", .sql },
    .{ "postgresql", .sql }, .{ "mysql", .sql },
    .{ "rs", .rust },        .{ "rust", .rust },
    .{ "go", .go },          .{ "golang", .go },
    .{ "java", .java },      .{ "kotlin", .java },
    .{ "kt", .java },        .{ "csharp", .java },
    .{ "cs", .java },        .{ "c#", .java },
    .{ "rb", .ruby },        .{ "ruby", .ruby },
    .{ "yaml", .config },    .{ "yml", .config },
    .{ "toml", .config },
});

/// Bound both source work and generated canvas shapes. Fall back as a whole, never
/// silently truncate a dense line or the remainder of a streaming answer.
pub fn highlight(a: std.mem.Allocator, text: []const u8, language: []const u8) ?[]const Span {
    var lower: [16]u8 = undefined;
    if (language.len == 0 or language.len > lower.len) return null;
    if (text.len == 0 or text.len > 32 * 1024) return null;
    const name = std.ascii.lowerString(lower[0..language.len], language);
    const lang = languages.get(name) orelse return null;
    if (!std.unicode.utf8ValidateSlice(text)) return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var breaks: usize = 0;
    while (lines.next()) |line| {
        breaks += 1 + std.mem.count(u8, line, "\t");
        if (breaks > 1024 or line.len > @import("../highlight_preview.zig").max_line_bytes)
            return null;
    }

    var spans: std.ArrayList(Span) = .empty;
    var at: usize = 0;
    while (at < text.len) {
        const start = at;
        const scope = next(text, &at, lang) orelse continue;
        if (spans.items.len == 1024) return null;
        spans.append(a, .{
            .start = @intCast(start),
            .end = @intCast(at),
            .scope = scope,
        }) catch return null;
    }
    return if (spans.items.len == 0) null else spans.items;
}

fn wordByte(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch >= 0x80;
}

fn next(text: []const u8, at: *usize, lang: Language) ?[]const u8 {
    const start = at.*;
    const rest = text[start..];
    const ch = rest[0];
    at.* += 1;
    const slash = switch (lang) {
        .c, .js, .zig, .go, .java, .rust, .jsonc => true,
        else => false,
    };
    const hash = switch (lang) {
        .shell, .python, .config, .ruby => true,
        else => false,
    };
    if ((ch == '#' and hash) or (slash and std.mem.startsWith(u8, rest, "//")) or
        (lang == .sql and std.mem.startsWith(u8, rest, "--")))
    {
        at.* = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        return "comment";
    }
    if (((slash and lang != .zig) or lang == .sql) and std.mem.startsWith(u8, rest, "/*")) {
        at.* = if (std.mem.indexOfPos(u8, text, start + 2, "*/")) |i| i + 2 else text.len;
        return "comment";
    }
    if (lang == .zig and std.mem.startsWith(u8, rest, "\\\\")) {
        at.* = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        return "string";
    }
    if (lang == .rust and ch == '\'' and rest.len > 1 and wordByte(rest[1])) {
        while (at.* < text.len and wordByte(text[at.*])) at.* += 1;
        if (at.* == text.len or text[at.*] != '\'') return "label";
    }
    const json = lang == .json or lang == .jsonc;
    if (ch == '"' or (ch == '\'' and lang != .json) or
        (ch == '`' and (lang == .js or lang == .go or lang == .shell or lang == .sql)))
    {
        const triple = lang == .python and rest.len >= 3 and rest[1] == ch and rest[2] == ch;
        const delimiter: []const u8 = if (triple) rest[0..3] else rest[0..1];
        at.* = start + delimiter.len;
        while (at.* < text.len) {
            const tail = text[at.*..];
            if (std.mem.startsWith(u8, tail, delimiter)) {
                at.* += delimiter.len;
                if (lang == .sql and at.* < text.len and text[at.*] == ch) {
                    at.* += 1;
                    continue;
                }
                break;
            }
            if (tail[0] == '\n' and !triple and ch != '`' and lang != .sql and lang != .shell)
                break;
            if (tail[0] == '\\' and tail.len > 1 and !(lang == .shell and ch == '\''))
                at.* += 1;
            at.* += 1;
        }
        if (json) {
            const tail = std.mem.trimStart(u8, text[at.*..], " \t\r\n");
            if (tail.len > 0 and tail[0] == ':') return "property";
        }
        return "string";
    }
    if (std.ascii.isDigit(ch) or
        (json and ch == '-' and rest.len > 1 and std.ascii.isDigit(rest[1])))
    {
        while (at.* < text.len) : (at.* += 1) {
            const b = text[at.*];
            if (std.ascii.isAlphanumeric(b) or b == '_') continue;
            if (at.* + 1 < text.len and std.ascii.isDigit(text[at.* + 1])) {
                if (b == '.') continue;
                if ((b == '-' or b == '+') and std.ascii.toLower(text[at.* - 1]) == 'e')
                    continue;
            }
            break;
        }
        return "number";
    }
    if ((lang == .zig and ch == '@') or (lang == .c and ch == '#') or
        (lang == .shell and ch == '$'))
    {
        while (at.* < text.len and wordByte(text[at.*])) at.* += 1;
        return if (lang == .shell) "property" else "attribute";
    }
    if (!wordByte(ch)) return null;
    while (at.* < text.len and wordByte(text[at.*])) at.* += 1;
    const word = text[start..at.*];
    if (lang == .config) {
        const tail = std.mem.trimStart(u8, text[at.*..], " \t");
        if (tail.len > 0 and (tail[0] == ':' or tail[0] == '=')) return "property";
    }
    if (wordScope(word, lang)) |scope| return scope;
    if (!json and at.* < text.len and text[at.*] == '(') return "function";
    return null;
}

fn oneOf(word: []const u8, choices: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, choices, ' ');
    while (it.next()) |candidate| if (std.mem.eql(u8, word, candidate)) return true;
    return false;
}

fn wordScope(raw: []const u8, lang: Language) ?[]const u8 {
    var buf: [16]u8 = undefined;
    if (raw.len > buf.len) return null;
    const word = if (lang == .sql or lang == .config)
        std.ascii.lowerString(buf[0..raw.len], raw)
    else
        raw;
    if (oneOf(word, "true false True False")) return "boolean";
    if (oneOf(word, "null nil None undefined nullptr NULL")) return "constant";
    const keywords: []const u8 = switch (lang) {
        .zig => "align allowzero and anyframe anytype asm async await break callconv catch " ++
            "comptime const continue defer else enum errdefer error export extern fn for if " ++
            "inline noalias noinline nosuspend opaque or orelse packed pub resume return " ++
            "linksection struct suspend switch test threadlocal try union unreachable usingnamespace " ++
            "var volatile while",
        .js => "as async await break case catch class const continue default delete do else enum " ++
            "export extends finally for from function if implements import in instanceof interface " ++
            "let new of private public readonly return static switch this throw try type typeof " ++
            "var while yield",
        .python => "and as assert async await break case class continue def del elif else except " ++
            "finally for from global if import in is lambda match nonlocal not or pass raise " ++
            "return try while with yield",
        .json, .jsonc, .config => return null,
        .c => "auto break case catch class const constexpr continue default delete do else enum " ++
            "explicit extern for if inline namespace new private protected public return sizeof " ++
            "static struct switch template this throw try typedef typename union using virtual while",
        .shell => "alias break case cd continue do done echo elif else esac eval exit export " ++
            "fi for foreach function if in local printf read return set source then until while",
        .sql => "add alter and as asc begin by case commit create database default delete desc " ++
            "distinct drop else end exists from group having in index inner insert into is join " ++
            "key left like limit not offset on or order outer primary right rollback select set " ++
            "table then union unique update values view when where with",
        .rust => "as async await break const continue crate dyn else enum extern fn for if impl " ++
            "in let loop match mod move mut pub ref return self static struct super trait type " ++
            "unsafe use where while",
        .go => "break case chan const continue default defer else fallthrough for func go goto " ++
            "if import interface map package range return select struct switch type var",
        .java => "abstract async await break case catch class const continue default do else enum " ++
            "extends final finally for foreach fun if implements import interface namespace new " ++
            "package private protected public return static switch this throw try using val var while",
        .ruby => "and begin break case class def do else elsif end for if in module next not or " ++
            "require rescue return then unless until when while yield",
    };
    if (oneOf(word, keywords)) return "keyword";
    if (oneOf(word, "bool boolean char double float int long short signed unsigned void string " ++
        "number str String usize isize u8 u16 u32 u64 u128 i8 i16 i32 i64 i128 f32 f64")) return "type";
    return null;
}
