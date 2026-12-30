//! Internal formula parser and box layout.
const std = @import("std");
const math = @import("root.zig");
const symbols = @import("symbols.zig");
const Box = math.Box;
const Color = math.Color;
const Error = math.Error;
const Font = math.Font;
const Layout = math.Layout;
const Measure = math.Measure;
const Op = math.Op;
const Style = math.Style;
const max_depth = math.max_depth;
const max_ops = math.max_ops;

pub fn parse(source: []const u8, measure: Measure, context: ?*anyopaque) Error!Layout {
    var parser: Parser = .{ .source = source, .measure = measure, .context = context };
    parser.layout.box = try parser.sequence(.{}, 0, false);
    if (parser.at != source.len) return error.Invalid;
    return parser.layout;
}

fn colorName(name: []const u8) ?Color {
    if (std.mem.eql(u8, name, "red")) return .red;
    if (std.mem.eql(u8, name, "blue")) return .blue;
    if (std.mem.eql(u8, name, "green")) return .green;
    return null;
}

const Parser = struct {
    source: []const u8,
    at: usize = 0,
    layout: Layout = .{},
    measure: Measure,
    context: ?*anyopaque,

    fn push(parser: *Parser, op: Op) Error!void {
        if (parser.layout.count == max_ops) return error.TooManyOps;
        parser.layout.ops[parser.layout.count] = op;
        parser.layout.count += 1;
    }

    fn glyph(parser: *Parser, codepoint: u21, style: Style) Error!Box {
        const metrics = parser.measure(parser.context, codepoint, style);
        if (!std.math.isFinite(metrics.width) or !std.math.isFinite(metrics.ascent) or
            !std.math.isFinite(metrics.descent) or !std.math.isFinite(metrics.em) or
            metrics.width < 0 or metrics.ascent < 0 or metrics.descent < 0 or metrics.em <= 0)
            return error.InvalidMetrics;
        const first = parser.layout.count;
        if (codepoint != 0) try parser.push(.{ .glyph = .{ .codepoint = codepoint, .style = style, .x = 0, .baseline = 0 } });
        return .{ .width = metrics.width, .up = metrics.ascent, .down = metrics.descent, .first = first, .last = parser.layout.count };
    }

    fn shift(parser: *Parser, box: Box, dx: f32, dy: f32) void {
        for (box.first..box.last) |i| {
            switch (parser.layout.ops[i]) {
                .glyph => {
                    parser.layout.ops[i].glyph.x += dx;
                    parser.layout.ops[i].glyph.baseline += dy;
                },
                .stroke => {
                    parser.layout.ops[i].stroke.x1 += dx;
                    parser.layout.ops[i].stroke.x2 += dx;
                    parser.layout.ops[i].stroke.y1 += dy;
                    parser.layout.ops[i].stroke.y2 += dy;
                },
            }
        }
    }

    fn append(parser: *Parser, row: *Box, item: Box, gap: f32) void {
        parser.shift(item, row.width + gap, 0);
        if (row.first == row.last) row.first = item.first;
        row.width += gap + item.width;
        row.up = @max(row.up, item.up);
        row.down = @max(row.down, item.down);
        row.last = item.last;
    }

    fn em(parser: *Parser, style: Style) Error!f32 {
        const metrics = parser.measure(parser.context, 0, style);
        if (!std.math.isFinite(metrics.em) or metrics.em <= 0 or metrics.em > 4096) return error.InvalidMetrics;
        return metrics.em;
    }

    fn sequence(parser: *Parser, style: Style, depth: usize, grouped: bool) Error!Box {
        if (depth > max_depth) return error.TooDeep;
        var row = Box{ .first = parser.layout.count, .last = parser.layout.count };
        while (parser.at < parser.source.len) {
            const ch = parser.source[parser.at];
            if (ch == '}') {
                if (!grouped) return error.Invalid;
                parser.at += 1;
                return row;
            }
            if (ch == '^' or ch == '_') return error.Invalid;
            const before = parser.at;
            const item = try parser.atom(style, depth);
            if (parser.at == before) return error.Invalid;
            const scripted = try parser.withScripts(style, depth, item);
            parser.append(&row, scripted, 0);
        }
        if (grouped) return error.Invalid;
        return row;
    }

    fn argument(parser: *Parser, style: Style, depth: usize) Error!Box {
        while (parser.at < parser.source.len and std.ascii.isWhitespace(parser.source[parser.at])) : (parser.at += 1) {}
        if (parser.at == parser.source.len) return error.Invalid;
        if (parser.source[parser.at] == '{') {
            parser.at += 1;
            return parser.sequence(style, depth + 1, true);
        }
        return parser.atom(style, depth + 1);
    }

    fn commandName(parser: *Parser) Error![]const u8 {
        parser.at += 1;
        if (parser.at == parser.source.len) return error.Invalid;
        const start = parser.at;
        if (std.ascii.isAlphabetic(parser.source[parser.at])) {
            while (parser.at < parser.source.len and std.ascii.isAlphabetic(parser.source[parser.at])) : (parser.at += 1) {}
        } else parser.at += 1;
        return parser.source[start..parser.at];
    }

    fn spacing(parser: *Parser, style: Style, factor: f32) Error!Box {
        return .{ .width = (try parser.em(style)) * factor, .first = parser.layout.count, .last = parser.layout.count };
    }

    fn groupRaw(parser: *Parser) Error![]const u8 {
        while (parser.at < parser.source.len and std.ascii.isWhitespace(parser.source[parser.at])) : (parser.at += 1) {}
        if (parser.at >= parser.source.len or parser.source[parser.at] != '{') return error.Invalid;
        parser.at += 1;
        const start = parser.at;
        var level: usize = 1;
        while (parser.at < parser.source.len) : (parser.at += 1) {
            switch (parser.source[parser.at]) {
                '{' => level += 1,
                '}' => {
                    level -= 1;
                    if (level == 0) {
                        const result = parser.source[start..parser.at];
                        parser.at += 1;
                        return result;
                    }
                },
                else => {},
            }
        }
        return error.Invalid;
    }

    fn literal(parser: *Parser, text: []const u8, style: Style) Error!Box {
        var row = Box{ .first = parser.layout.count, .last = parser.layout.count };
        var i: usize = 0;
        while (i < text.len) {
            const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return error.Invalid;
            if (i + len > text.len) return error.Invalid;
            const cp = std.unicode.utf8Decode(text[i .. i + len]) catch return error.Invalid;
            parser.append(&row, try parser.glyph(cp, style), 0);
            i += len;
        }
        return row;
    }

    fn accent(parser: *Parser, body: Box, style: Style, arrow: bool) Error!Box {
        const em_size = try parser.em(style);
        const gap = @max(1, em_size / 10);
        const y = -body.up - gap;
        parser.shift(body, 0, 0);
        try parser.push(.{ .stroke = .{ .x1 = 0, .y1 = y, .x2 = body.width, .y2 = y, .width = @max(1, em_size / 18) } });
        if (arrow) {
            const wing = @max(2, em_size / 5);
            try parser.push(.{ .stroke = .{ .x1 = body.width, .y1 = y, .x2 = body.width - wing, .y2 = y + wing / 2, .width = @max(1, em_size / 18) } });
            try parser.push(.{ .stroke = .{ .x1 = body.width, .y1 = y, .x2 = body.width - wing, .y2 = y - wing / 2, .width = @max(1, em_size / 18) } });
        }
        return .{ .width = body.width, .up = body.up + gap, .down = body.down, .first = body.first, .last = parser.layout.count };
    }

    fn withScripts(parser: *Parser, style: Style, depth: usize, base: Box) Error!Box {
        var result = base;
        var upper: ?Box = null;
        var lower: ?Box = null;
        while (parser.at < parser.source.len and (parser.source[parser.at] == '^' or parser.source[parser.at] == '_')) {
            const marker = parser.source[parser.at];
            parser.at += 1;
            if (marker == '^') {
                if (upper != null) return error.Invalid;
                upper = try parser.argument(smaller(style), depth);
            } else {
                if (lower != null) return error.Invalid;
                lower = try parser.argument(smaller(style), depth);
            }
        }
        if (upper == null and lower == null) return result;
        const em_size = try parser.em(style);
        const gap = @max(1, em_size / 10);
        const x = result.width + gap;
        var script_width: f32 = 0;
        var lower_top = -std.math.inf(f32);
        if (upper) |u| {
            const y = -@max(em_size / 2, result.up - em_size / 4) - u.down;
            parser.shift(u, x, y);
            lower_top = y + u.down + em_size * 0.15;
            result.up = @max(result.up, u.up - y);
            script_width = @max(script_width, u.width);
        }
        if (lower) |l| {
            // Cambria Math uses a 0.20 em shift and limits the top to 0.37 em above baseline.
            const y = @max(em_size * 0.20, l.up - em_size * 0.37, lower_top + l.up);
            parser.shift(l, x, y);
            result.down = @max(result.down, y + l.down);
            script_width = @max(script_width, l.width);
        }
        // Reserve space after the script before the next atom (e.g. punctuation).
        result.width += gap + script_width + em_size * 0.08;
        result.last = parser.layout.count;
        return result;
    }

    fn delimiter(parser: *Parser, style: Style) Error!Box {
        if (parser.at >= parser.source.len) return error.Invalid;
        if (parser.source[parser.at] == '\\') {
            const name = try parser.commandName();
            if (symbols.get(name)) |cp| return parser.glyph(cp, style);
            return error.UnsupportedCommand;
        }
        const len = if (parser.source[parser.at] < 0x80) @as(usize, 1) else std.unicode.utf8ByteSequenceLength(parser.source[parser.at]) catch return error.Invalid;
        if (parser.at + len > parser.source.len) return error.Invalid;
        const cp = std.unicode.utf8Decode(parser.source[parser.at .. parser.at + len]) catch return error.Invalid;
        parser.at += len;
        return parser.glyph(cp, style);
    }

    fn groupLiteral(parser: *Parser, style: Style) Error!Box {
        return parser.literal(try parser.groupRaw(), style);
    }

    fn fragment(parser: *Parser, source: []const u8, style: Style, depth: usize) Error!Box {
        var child: Parser = .{ .source = source, .measure = parser.measure, .context = parser.context };
        const box = try child.sequence(style, depth, false);
        if (child.at != source.len) return error.Invalid;
        const first = parser.layout.count;
        for (child.layout.operations()) |op| try parser.push(op);
        return .{ .width = box.width, .up = box.up, .down = box.down, .first = first, .last = parser.layout.count };
    }

    fn environment(parser: *Parser, env: []const u8, style: Style, depth: usize) Error!Box {
        const begin = std.mem.indexOfPos(u8, parser.source, parser.at, "\\end{") orelse return error.Invalid;
        const name_start = begin + 5;
        if (name_start + env.len + 1 > parser.source.len or
            !std.mem.eql(u8, parser.source[name_start .. name_start + env.len], env) or
            parser.source[name_start + env.len] != '}') return error.Invalid;
        const body = parser.source[parser.at..begin];
        parser.at = name_start + env.len + 1;
        if (std.mem.eql(u8, env, "matrix") or std.mem.eql(u8, env, "pmatrix") or
            std.mem.eql(u8, env, "bmatrix") or std.mem.eql(u8, env, "vmatrix") or
            std.mem.eql(u8, env, "Vmatrix") or std.mem.eql(u8, env, "cases") or
            std.mem.eql(u8, env, "align") or std.mem.eql(u8, env, "aligned"))
            return parser.rows(body, style, depth + 1, env);
        return parser.fragment(body, style, depth + 1);
    }

    fn rows(parser: *Parser, source: []const u8, style: Style, depth: usize, env: []const u8) Error!Box {
        var result = Box{ .first = parser.layout.count, .last = parser.layout.count };
        var row_start: usize = 0;
        var row_y: f32 = 0;
        var max_width: f32 = 0;
        while (true) {
            const row_end = std.mem.indexOfPos(u8, source, row_start, "\\\\") orelse source.len;
            const row_source = source[row_start..row_end];
            var cell_start: usize = 0;
            var row_width: f32 = 0;
            var row_up: f32 = 0;
            var row_down: f32 = 0;
            while (true) {
                const cell_end = std.mem.indexOfScalarPos(u8, row_source, cell_start, '&') orelse row_source.len;
                const cell = std.mem.trim(u8, row_source[cell_start..cell_end], " \t\r\n");
                const box = try parser.fragment(cell, style, depth);
                parser.shift(box, row_width, row_y);
                row_width += box.width + (try parser.em(style)) * 0.7;
                row_up = @max(row_up, box.up - row_y);
                row_down = @max(row_down, box.down + row_y);
                if (cell_end == row_source.len) break;
                cell_start = cell_end + 1;
            }
            max_width = @max(max_width, row_width);
            result.up = @max(result.up, row_up);
            result.down = @max(result.down, row_down);
            result.last = parser.layout.count;
            if (row_end == source.len) break;
            row_y += row_up + row_down + (try parser.em(style)) * 0.35;
            row_start = row_end + 2;
        }
        result.width = max_width;
        if (std.mem.eql(u8, env, "cases")) {
            const em_size = try parser.em(style);
            const brace = @max(5, em_size * 0.62);
            const top = -result.up;
            const bottom = result.down;
            const middle = (top + bottom) / 2;
            const stroke_width = @max(1, em_size / 18);
            const first = parser.layout.count;
            parser.shift(result, brace, 0);
            try parser.push(.{ .stroke = .{ .x1 = brace, .y1 = top, .x2 = brace * 0.42, .y2 = top + (middle - top) * 0.20, .width = stroke_width } });
            try parser.push(.{ .stroke = .{ .x1 = brace * 0.42, .y1 = top + (middle - top) * 0.20, .x2 = brace * 0.42, .y2 = middle - (middle - top) * 0.12, .width = stroke_width } });
            try parser.push(.{ .stroke = .{ .x1 = brace * 0.42, .y1 = middle - (middle - top) * 0.12, .x2 = 0, .y2 = middle, .width = stroke_width } });
            try parser.push(.{ .stroke = .{ .x1 = 0, .y1 = middle, .x2 = brace * 0.42, .y2 = middle + (bottom - middle) * 0.12, .width = stroke_width } });
            try parser.push(.{ .stroke = .{ .x1 = brace * 0.42, .y1 = middle + (bottom - middle) * 0.12, .x2 = brace * 0.42, .y2 = bottom - (bottom - middle) * 0.20, .width = stroke_width } });
            try parser.push(.{ .stroke = .{ .x1 = brace * 0.42, .y1 = bottom - (bottom - middle) * 0.20, .x2 = brace, .y2 = bottom, .width = stroke_width } });
            result.width += brace;
            result.first = @min(result.first, first);
            result.last = parser.layout.count;
        } else if (std.mem.eql(u8, env, "pmatrix") or std.mem.eql(u8, env, "bmatrix") or std.mem.eql(u8, env, "vmatrix") or std.mem.eql(u8, env, "Vmatrix")) {
            const em_size = try parser.em(style);
            const pad = @max(4, em_size * 0.45);
            const content_width = result.width;
            parser.shift(result, pad, 0);
            result.width = content_width + 2 * pad;
            const left_x = 0;
            const right_x = result.width;
            const top = -result.up;
            const bottom = result.down;
            const stroke_width = @max(1, em_size / 18);
            const first = parser.layout.count;
            try parser.push(.{ .stroke = .{ .x1 = left_x, .y1 = top, .x2 = left_x, .y2 = bottom, .width = stroke_width } });
            try parser.push(.{ .stroke = .{ .x1 = right_x, .y1 = top, .x2 = right_x, .y2 = bottom, .width = stroke_width } });
            if (std.mem.eql(u8, env, "bmatrix")) {
                try parser.push(.{ .stroke = .{ .x1 = left_x, .y1 = top, .x2 = left_x + pad * 0.45, .y2 = top, .width = stroke_width } });
                try parser.push(.{ .stroke = .{ .x1 = left_x, .y1 = bottom, .x2 = left_x + pad * 0.45, .y2 = bottom, .width = stroke_width } });
                try parser.push(.{ .stroke = .{ .x1 = right_x, .y1 = top, .x2 = right_x - pad * 0.45, .y2 = top, .width = stroke_width } });
                try parser.push(.{ .stroke = .{ .x1 = right_x, .y1 = bottom, .x2 = right_x - pad * 0.45, .y2 = bottom, .width = stroke_width } });
            } else if (std.mem.eql(u8, env, "Vmatrix")) {
                try parser.push(.{ .stroke = .{ .x1 = left_x + stroke_width * 2, .y1 = top, .x2 = left_x + stroke_width * 2, .y2 = bottom, .width = stroke_width } });
                try parser.push(.{ .stroke = .{ .x1 = right_x - stroke_width * 2, .y1 = top, .x2 = right_x - stroke_width * 2, .y2 = bottom, .width = stroke_width } });
            }
            result.first = @min(result.first, first);
            result.last = parser.layout.count;
        }
        return result;
    }

    fn bracketRaw(parser: *Parser) Error!?[]const u8 {
        if (parser.at >= parser.source.len or parser.source[parser.at] != '[') return null;
        parser.at += 1;
        const start = parser.at;
        var level: usize = 1;
        while (parser.at < parser.source.len) : (parser.at += 1) {
            switch (parser.source[parser.at]) {
                '[' => level += 1,
                ']' => {
                    level -= 1;
                    if (level == 0) {
                        const result = parser.source[start..parser.at];
                        parser.at += 1;
                        return result;
                    }
                },
                else => {},
            }
        }
        return error.Invalid;
    }

    fn skipBracket(parser: *Parser) Error!void {
        _ = try parser.bracketRaw();
    }

    fn atom(parser: *Parser, style: Style, depth: usize) Error!Box {
        if (depth > max_depth) return error.TooDeep;
        const ch = parser.source[parser.at];
        if (ch == '{') {
            parser.at += 1;
            return parser.sequence(style, depth + 1, true);
        }
        if (ch == '\\') {
            const name = try parser.commandName();
            if (std.mem.eql(u8, name, "begin")) {
                const env = try parser.groupRaw();
                return parser.environment(env, style, depth);
            }
            if (std.mem.eql(u8, name, "textcolor")) {
                const color = colorName(try parser.groupRaw()) orelse return error.Invalid;
                var colored = style;
                colored.color = color;
                return parser.argument(colored, depth);
            }
            if (std.mem.eql(u8, name, "color")) {
                const color = colorName(try parser.groupRaw()) orelse return error.Invalid;
                var colored = style;
                colored.color = color;
                return parser.sequence(colored, depth, false);
            }
            if (std.mem.eql(u8, name, "frac") or std.mem.eql(u8, name, "dfrac") or std.mem.eql(u8, name, "tfrac")) {
                const fraction_style = if (std.mem.eql(u8, name, "tfrac")) smaller(style) else style;
                const numerator = try parser.argument(smaller(fraction_style), depth);
                const denominator = try parser.argument(smaller(fraction_style), depth);
                const em_size = try parser.em(fraction_style);
                const gap = @max(2, em_size / 7);
                const width = @max(numerator.width, denominator.width) + 2 * gap;
                const axis = -em_size / 4;
                const top_y = axis - gap - numerator.down;
                const bottom_y = axis + gap + denominator.up;
                parser.shift(numerator, (width - numerator.width) / 2, top_y);
                parser.shift(denominator, (width - denominator.width) / 2, bottom_y);
                const first = numerator.first;
                try parser.push(.{ .stroke = .{ .x1 = 0, .y1 = axis, .x2 = width, .y2 = axis, .width = @max(1, em_size / 18) } });
                const result: Box = .{ .width = width, .up = numerator.up - top_y, .down = @max(0, bottom_y + denominator.down), .first = first, .last = parser.layout.count };
                return result;
            }
            if (std.mem.eql(u8, name, "sqrt")) {
                try parser.skipBracket();
                const body = try parser.argument(style, depth);
                const em_size = try parser.em(style);
                const hook = @max(5, em_size / 2);
                const gap = @max(2, em_size / 9);
                const top_y = -body.up - gap;
                const bottom_y = @max(0, body.down - @max(1, em_size / 17));
                parser.shift(body, hook, 0);
                const first = body.first;
                try parser.push(.{ .stroke = .{ .x1 = 0, .y1 = bottom_y - hook / 2, .x2 = hook / 4, .y2 = bottom_y - hook, .width = @max(1, em_size / 17) } });
                try parser.push(.{ .stroke = .{ .x1 = hook / 4, .y1 = bottom_y - hook, .x2 = hook / 2, .y2 = bottom_y, .width = @max(1, em_size / 17) } });
                try parser.push(.{ .stroke = .{ .x1 = hook / 2, .y1 = bottom_y, .x2 = hook, .y2 = top_y, .width = @max(1, em_size / 17) } });
                try parser.push(.{ .stroke = .{ .x1 = hook, .y1 = top_y, .x2 = hook + body.width, .y2 = top_y, .width = @max(1, em_size / 17) } });
                const result: Box = .{ .width = hook + body.width + gap, .up = body.up + gap, .down = body.down, .first = first, .last = parser.layout.count };
                return result;
            }
            if (std.mem.eql(u8, name, "text") or std.mem.eql(u8, name, "mathrm") or std.mem.eql(u8, name, "operatorname") or std.mem.eql(u8, name, "mathit") or std.mem.eql(u8, name, "mathtt") or std.mem.eql(u8, name, "mathcal") or std.mem.eql(u8, name, "mathscr")) {
                const font: Font = if (std.mem.eql(u8, name, "text") or std.mem.eql(u8, name, "mathrm") or std.mem.eql(u8, name, "operatorname")) .upright else if (std.mem.eql(u8, name, "mathtt")) .mono else if (std.mem.eql(u8, name, "mathcal") or std.mem.eql(u8, name, "mathscr")) .calligraphic else if (std.mem.eql(u8, name, "mathit")) .italic else .upright;
                return parser.groupLiteral(.{ .level = style.level, .font = font, .color = style.color });
            }
            if (std.mem.eql(u8, name, "mathbf") or std.mem.eql(u8, name, "mathbb") or std.mem.eql(u8, name, "boldsymbol") or std.mem.eql(u8, name, "bm")) {
                const font: Font = if (std.mem.eql(u8, name, "mathbb")) .blackboard else .bold;
                return parser.groupLiteral(.{ .level = style.level, .font = font, .color = style.color });
            }
            if (std.mem.eql(u8, name, "left") or std.mem.eql(u8, name, "right")) return parser.delimiter(style);
            if (std.mem.eql(u8, name, "quad")) return parser.spacing(style, 1);
            if (std.mem.eql(u8, name, "qquad")) return parser.spacing(style, 2);
            if (std.mem.eql(u8, name, " ")) return parser.spacing(style, 0.3333);
            if (std.mem.eql(u8, name, "\\")) return parser.spacing(style, 0);
            if (std.mem.eql(u8, name, "backslash")) return parser.glyph('\\', style);
            if (std.mem.eql(u8, name, ",")) return parser.spacing(style, 0.1667);
            if (std.mem.eql(u8, name, ";")) return parser.spacing(style, 0.2778);
            if (std.mem.eql(u8, name, ":")) return parser.spacing(style, 0.2222);
            if (std.mem.eql(u8, name, "!")) return parser.spacing(style, -0.1667);
            if (std.mem.eql(u8, name, "overline") or std.mem.eql(u8, name, "underline") or std.mem.eql(u8, name, "bar") or std.mem.eql(u8, name, "hat") or std.mem.eql(u8, name, "dot") or std.mem.eql(u8, name, "ddot")) return parser.accent(try parser.argument(style, depth), style, false);
            if (std.mem.eql(u8, name, "vec") or std.mem.eql(u8, name, "overrightarrow") or std.mem.eql(u8, name, "overleftarrow")) return parser.accent(try parser.argument(style, depth), style, true);
            if (std.mem.eql(u8, name, "overset") or std.mem.eql(u8, name, "underset") or std.mem.eql(u8, name, "xlongequal")) {
                try parser.skipBracket();
                _ = try parser.argument(smaller(style), depth);
                return parser.argument(style, depth);
            }
            if (std.mem.eql(u8, name, "log") or std.mem.eql(u8, name, "ln") or
                std.mem.eql(u8, name, "exp") or std.mem.eql(u8, name, "sin") or
                std.mem.eql(u8, name, "cos") or std.mem.eql(u8, name, "tan") or
                std.mem.eql(u8, name, "lim"))
                return parser.literal(name, .{ .level = style.level, .font = .upright, .color = style.color });
            if (symbols.get(name)) |cp| return parser.glyph(cp, style);
            return error.UnsupportedCommand;
        }
        const first = parser.at;
        const len = if (ch < 0x80) @as(usize, 1) else std.unicode.utf8ByteSequenceLength(ch) catch return error.Invalid;
        if (parser.at + len > parser.source.len or !std.unicode.utf8ValidateSlice(parser.source[parser.at .. parser.at + len])) return error.Invalid;
        parser.at += len;
        const cp = std.unicode.utf8Decode(parser.source[first..parser.at]) catch return error.Invalid;
        if (cp == '^' or cp == '_') return error.Invalid;
        var glyph_style = style;
        // Math punctuation follows the main baseline and is upright.
        if (style.font == .italic and (cp == ',' or cp == ';')) glyph_style.font = .upright;
        return parser.glyph(cp, glyph_style);
    }
};

fn smaller(style: Style) Style {
    var result = style;
    result.level = @min(style.level + 1, 2);
    return result;
}
