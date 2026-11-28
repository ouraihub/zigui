const std = @import("std");
const c = @import("syntax_c");
const regex = @import("regex.zig");
const Budget = @import("budget.zig").Budget;
const Allocator = std.mem.Allocator;

pub const CompileError = regex.CompileError || error{ InvalidPredicate, UnsupportedPredicate };
pub const MatchError = regex.MatchError;
const Step = c.TSQueryPredicateStep;
const Operand = union(enum) { capture: u32, string: []const u8 };

pub const Pattern = struct {
    start: u32 = 0,
    end: u32 = 0,
    priority: i32 = 100,
};

pub const Predicate = union(enum) {
    eq: struct { capture: u32, rhs: Operand },
    match: struct { capture: u32, code: regex.Code },
    any_of: struct { capture: u32, strings: []const Step },

    pub fn deinit(p: Predicate) void {
        if (p == .match) regex.free(p.match.code);
    }
};

pub fn compile(
    gpa: Allocator,
    query: *const c.TSQuery,
    patterns: []Pattern,
) CompileError![]Predicate {
    var predicates: std.ArrayList(Predicate) = .empty;
    errdefer {
        for (predicates.items) |p| p.deinit();
        predicates.deinit(gpa);
    }
    var compiler: regex.Compiler = .{};
    defer compiler.deinit();
    for (patterns, 0..) |*pattern, index| {
        const pattern_id: u32 = @intCast(index);
        var count: u32 = 0;
        const steps = c.ts_query_predicates_for_pattern(query, pattern_id, &count);
        pattern.* = .{ .start = @intCast(predicates.items.len) };
        if (count == 0) {
            pattern.end = pattern.start;
            continue;
        }
        var seen_priority = false;
        var rest = steps[0..count];
        while (rest.len != 0) {
            const end = for (rest, 0..) |step, i| {
                if (step.type == c.TSQueryPredicateStepTypeDone) break i;
            } else return error.InvalidPredicate;
            const form = rest[0..end];
            rest = rest[end + 1 ..];
            if (form.len == 0) return error.InvalidPredicate;
            const name = try string(query, form[0]);
            const args = form[1..];
            if (equal(name, "set!")) {
                if (seen_priority or args.len != 2 or !equal(try string(query, args[0]), "priority"))
                    return error.InvalidPredicate;
                pattern.priority = try parsePriority(try string(query, args[1]));
                seen_priority = true;
                continue;
            }
            try predicates.ensureUnusedCapacity(gpa, 1);
            const p = try compilePredicate(query, pattern_id, &compiler, name, args);
            predicates.appendAssumeCapacity(p);
        }
        pattern.end = @intCast(predicates.items.len);
    }
    return predicates.toOwnedSlice(gpa);
}

fn compilePredicate(
    query: *const c.TSQuery,
    pattern: u32,
    compiler: *regex.Compiler,
    name: []const u8,
    args: []const Step,
) CompileError!Predicate {
    if (equal(name, "eq?")) {
        if (args.len != 2) return error.InvalidPredicate;
        const lhs = try capture(query, pattern, args[0]);
        const rhs: Operand = switch (args[1].type) {
            c.TSQueryPredicateStepTypeCapture => .{ .capture = try capture(query, pattern, args[1]) },
            c.TSQueryPredicateStepTypeString => .{ .string = try string(query, args[1]) },
            else => return error.InvalidPredicate,
        };
        return .{ .eq = .{ .capture = lhs, .rhs = rhs } };
    }
    if (equal(name, "match?")) {
        if (args.len != 2) return error.InvalidPredicate;
        const id = try capture(query, pattern, args[0]);
        return .{ .match = .{ .capture = id, .code = try compiler.compile(try string(query, args[1])) } };
    }
    if (equal(name, "any-of?")) {
        if (args.len < 2) return error.InvalidPredicate;
        const id = try capture(query, pattern, args[0]);
        for (args[1..]) |arg| _ = try string(query, arg);
        return .{ .any_of = .{ .capture = id, .strings = args[1..] } };
    }
    return error.UnsupportedPredicate;
}

fn parsePriority(text: []const u8) error{InvalidPredicate}!i32 {
    const digits = if (text.len != 0 and (text[0] == '+' or text[0] == '-')) text[1..] else text;
    if (digits.len == 0) return error.InvalidPredicate;
    for (digits) |digit| if (!std.ascii.isDigit(digit)) return error.InvalidPredicate;
    return std.fmt.parseInt(i32, text, 10) catch error.InvalidPredicate;
}

fn capture(query: *const c.TSQuery, pattern: u32, step: Step) error{InvalidPredicate}!u32 {
    if (step.type != c.TSQueryPredicateStepTypeCapture or
        c.ts_query_capture_quantifier_for_id(query, pattern, step.value_id) == c.TSQuantifierZero)
        return error.InvalidPredicate;
    return step.value_id;
}

fn string(query: *const c.TSQuery, step: Step) error{InvalidPredicate}![]const u8 {
    if (step.type != c.TSQueryPredicateStepTypeString) return error.InvalidPredicate;
    return literal(query, step.value_id);
}

fn literal(query: *const c.TSQuery, id: u32) []const u8 {
    var len: u32 = 0;
    const ptr = c.ts_query_string_value_for_id(query, id, &len);
    return if (len == 0) "" else ptr[0..len];
}

pub const Matcher = struct {
    query: *const c.TSQuery,
    text: []const u8,
    budget: *Budget,
    re: ?regex.Matcher = null,

    pub fn deinit(m: Matcher) void {
        if (m.re) |re| re.deinit();
    }

    pub fn accepts(
        m: *Matcher,
        predicates: []const Predicate,
        captures: []const c.TSQueryCapture,
    ) MatchError!bool {
        for (predicates) |p| {
            if (m.budget.tick()) return error.Timeout;
            switch (p) {
                .eq => |eq| switch (eq.rhs) {
                    .string => |s| {
                        for (captures) |cap| {
                            if (m.budget.tick()) return error.Timeout;
                            if (cap.index == eq.capture and !equal(m.nodeText(cap.node), s)) return false;
                        }
                    },
                    .capture => |id| {
                        var left = CaptureTexts{ .text = m.text, .captures = captures, .id = eq.capture };
                        var right = CaptureTexts{ .text = m.text, .captures = captures, .id = id };
                        while (try left.next(m.budget)) |s| {
                            const other = (try right.next(m.budget)) orelse return false;
                            if (!equal(s, other)) return false;
                        }
                        if (try right.next(m.budget) != null) return false;
                    },
                },
                .match => |re| {
                    for (captures) |cap| {
                        if (m.budget.tick()) return error.Timeout;
                        if (cap.index != re.capture) continue;
                        const start = c.ts_node_start_byte(cap.node);
                        const end = c.ts_node_end_byte(cap.node);
                        if (end < start or end > m.text.len or
                            (start < m.text.len and (m.text[start] & 0xc0) == 0x80) or
                            (end < m.text.len and (m.text[end] & 0xc0) == 0x80)) return false;
                        if (m.re == null) m.re = try regex.Matcher.init(m.budget);
                        if (!try m.re.?.matches(re.code, m.text[start..end])) return false;
                    }
                },
                .any_of => |any_of| {
                    for (captures) |cap| {
                        if (m.budget.tick()) return error.Timeout;
                        if (cap.index != any_of.capture) continue;
                        const value = m.nodeText(cap.node);
                        for (any_of.strings) |arg| {
                            if (m.budget.tick()) return error.Timeout;
                            if (equal(value, literal(m.query, arg.value_id))) break;
                        } else return false;
                    }
                },
            }
        }
        return true;
    }

    fn nodeText(m: Matcher, node: c.TSNode) []const u8 {
        return m.text[c.ts_node_start_byte(node)..c.ts_node_end_byte(node)];
    }
};

const CaptureTexts = struct {
    text: []const u8,
    captures: []const c.TSQueryCapture,
    id: u32,

    fn next(it: *CaptureTexts, budget: *Budget) error{Timeout}!?[]const u8 {
        while (it.captures.len != 0) {
            if (budget.tick()) return error.Timeout;
            const cap = it.captures[0];
            it.captures = it.captures[1..];
            if (cap.index == it.id) {
                return it.text[c.ts_node_start_byte(cap.node)..c.ts_node_end_byte(cap.node)];
            }
        }
        return null;
    }
};

fn equal(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
