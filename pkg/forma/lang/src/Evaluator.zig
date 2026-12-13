//! Forma-Pipe 解析与执行。边解析边求值，不建语法树；求值顺序和错误文字与参照引擎一致。
//!
//!   stmt  := ID '=' expr | expr
//!   expr  := arith ('|' ID '(' args ')')*
//!   arith := term (('+'|'-') term)* ; term := unary (('*'|'/') unary)*
//!   unary := ('-'|'+') unary | atom
//!   atom  := NUM | STR | '(' [expr (',' expr)* [',']] ')' | '[' [expr (',' expr)*] ']'
//!          | ID '(' args ')' | ID

const std = @import("std");
const forma_scene = @import("zigui_forma_scene");
const decimal = @import("zigui_forma_mesh").decimal;
const lexer = @import("lexer.zig");
const value = @import("value.zig");
const calls = @import("calls.zig");
const pipe_ops = @import("pipe_ops.zig");

const Allocator = std.mem.Allocator;
const Scene = forma_scene.Scene;
const Diagnostic = forma_scene.Diagnostic;
const Token = lexer.Token;
const Value = value.Value;
const Args = value.Args;
const Error = value.Error;
const Evaluator = @This();

pub const max_depth = 128;

gpa: Allocator,
scene: *Scene,
diag: *Diagnostic,
toks: []const Token,
loader: ?value.Loader = null,
pos: usize = 0,
depth: usize = 0,
stmts: usize = 0,
/// 内部字段：变量表；名字借用源码，值归本对象所有。
vars: std.ArrayList(Var) = .empty,

const Var = struct { name: []const u8, value: Value };

pub fn deinit(self: *Evaluator) void {
    for (self.vars.items) |*v| v.value.deinit(self.gpa);
    self.vars.deinit(self.gpa);
    self.* = undefined;
}

fn peek(self: *const Evaluator) Token {
    return self.toks[self.pos];
}

fn peekIs(self: *const Evaluator, t: lexer.Tag) bool {
    return self.toks[self.pos].tag == t;
}

pub fn line(self: *const Evaluator) usize {
    return self.toks[self.pos].line;
}

fn bump(self: *Evaluator) Token {
    const t = self.toks[self.pos];
    if (self.pos + 1 < self.toks.len) self.pos += 1;
    return t;
}

fn nextIs(self: *const Evaluator, t: lexer.Tag) bool {
    return self.pos + 1 < self.toks.len and self.toks[self.pos + 1].tag == t;
}

fn expect(self: *Evaluator, t: lexer.Tag) Error!void {
    if (self.peekIs(t)) {
        _ = self.bump();
        return;
    }
    try self.diag.set(self.gpa, "line {d}: expected {s}, got {f}", .{
        self.line(), lexer.tagName(t), self.peek(),
    });
    return error.Syntax;
}

fn enter(self: *Evaluator) Error!void {
    self.depth += 1;
    if (self.depth > max_depth) {
        try self.diag.set(self.gpa, "line {d}: expression nesting exceeds limit ({d})", .{
            self.line(), max_depth,
        });
        return error.LimitExceeded;
    }
}

/// 执行全部语句。
pub fn run(self: *Evaluator) Error!void {
    while (!self.peekIs(.eof)) {
        while (self.peekIs(.newline)) _ = self.bump();
        if (self.peekIs(.eof)) break;
        self.stmts += 1;
        const max = self.scene.max_statements;
        if (max > 0 and self.stmts > max) {
            try self.diag.set(self.gpa, "script exceeds maximum statement limit ({d})", .{max});
            return error.LimitExceeded;
        }
        try self.parseStmt();
        while (self.peekIs(.newline)) _ = self.bump();
    }
}

fn parseStmt(self: *Evaluator) Error!void {
    if (self.peekIs(.ident) and self.nextIs(.eq)) {
        const name = self.bump().text;
        _ = self.bump();
        var v = try self.parsePipe();
        errdefer v.deinit(self.gpa);
        if (v == .mesh) try self.scene.setPart(self.gpa, name, &v.mesh, self.diag);
        try self.setVar(name, v);
        return;
    }
    var v = try self.parsePipe();
    defer v.deinit(self.gpa);
    if (v == .mesh and self.scene.partList().len == 0)
        try self.scene.setPart(self.gpa, "result", &v.mesh, self.diag);
}

/// 接管 `v`。
fn setVar(self: *Evaluator, name: []const u8, v: Value) Error!void {
    for (self.vars.items) |*slot| if (std.mem.eql(u8, slot.name, name)) {
        slot.value.deinit(self.gpa);
        slot.value = v;
        return;
    };
    try self.vars.append(self.gpa, .{ .name = name, .value = v });
}

pub fn parsePipe(self: *Evaluator) Error!Value {
    try self.enter();
    defer self.depth -= 1;
    var cur = try self.parseAdd();
    errdefer cur.deinit(self.gpa);
    while (self.peekIs(.pipe)) {
        _ = self.bump();
        const ln = self.line();
        const op = self.bump();
        if (op.tag != .ident) {
            try self.diag.set(self.gpa, "line {d}: expected op name after '|', got {f}", .{
                ln, op,
            });
            return error.Syntax;
        }
        var args = try self.parseCallArgs();
        defer args.deinit(self.gpa);
        if (cur != .mesh) {
            try self.diag.set(self.gpa, "line {d}: pipe into '{s}': expected mesh", .{
                ln, op.text,
            });
            return error.TypeMismatch;
        }
        try pipe_ops.apply(self, &cur.mesh, op.text, &args, ln);
    }
    return cur;
}

fn parseAdd(self: *Evaluator) Error!Value {
    var lhs = try self.parseMul();
    while (self.peekIs(.plus) or self.peekIs(.minus)) {
        const add = self.bump().tag == .plus;
        var rhs = self.parseMul() catch |e| {
            lhs.deinit(self.gpa);
            return e;
        };
        const r = try self.arith(&lhs, &rhs, if (add) .add else .sub);
        lhs = r;
    }
    return lhs;
}

fn parseMul(self: *Evaluator) Error!Value {
    var lhs = try self.parseUnary();
    while (self.peekIs(.star) or self.peekIs(.slash)) {
        const mul = self.bump().tag == .star;
        var rhs = self.parseUnary() catch |e| {
            lhs.deinit(self.gpa);
            return e;
        };
        const r = try self.arith(&lhs, &rhs, if (mul) .mul else .div);
        lhs = r;
    }
    return lhs;
}

/// 消耗两个操作数。
fn arith(self: *Evaluator, lhs: *Value, rhs: *Value, op: enum { add, sub, mul, div }) Error!Value {
    defer lhs.deinit(self.gpa);
    defer rhs.deinit(self.gpa);
    const ctx: value.Ctx = .{ .gpa = self.gpa, .diag = self.diag, .text = "arithmetic" };
    const a = try ctx.num(lhs);
    const b = try ctx.num(rhs);
    const r = switch (op) {
        .add => a + b,
        .sub => a - b,
        .mul => a * b,
        .div => a / b,
    };
    return .{ .num = try finite(ctx, r) };
}

pub fn finite(ctx: value.Ctx, v: f64) Error!f64 {
    if (std.math.isFinite(v)) return v;
    return ctx.fail(error.InvalidValue, "non-finite numeric result ({f})", .{decimal.display(v)});
}

fn parseUnary(self: *Evaluator) Error!Value {
    try self.enter();
    defer self.depth -= 1;
    if (self.peekIs(.minus)) {
        _ = self.bump();
        var v = try self.parseUnary();
        defer v.deinit(self.gpa);
        const ctx: value.Ctx = .{ .gpa = self.gpa, .diag = self.diag, .text = "unary '-'" };
        return .{ .num = -(try ctx.num(&v)) };
    }
    if (self.peekIs(.plus)) {
        _ = self.bump();
        return self.parseUnary();
    }
    return self.parseAtom();
}

fn parseAtom(self: *Evaluator) Error!Value {
    const ln = self.line();
    const t = self.bump();
    switch (t.tag) {
        .num => return .{ .num = t.num },
        .str => return .{ .str = t.text },
        .lparen => {
            if (self.peekIs(.rparen)) {
                _ = self.bump();
                return .{ .list = try self.gpa.alloc(Value, 0) };
            }
            var first = try self.parsePipe();
            if (!self.peekIs(.comma)) {
                errdefer first.deinit(self.gpa);
                try self.expect(.rparen);
                return first;
            }
            var items: std.ArrayList(Value) = .empty;
            errdefer {
                for (items.items) |*v| v.deinit(self.gpa);
                items.deinit(self.gpa);
            }
            items.append(self.gpa, first) catch |e| {
                first.deinit(self.gpa);
                return e;
            };
            while (self.peekIs(.comma)) {
                _ = self.bump();
                if (self.peekIs(.rparen)) break;
                var v = try self.parsePipe();
                items.append(self.gpa, v) catch |e| {
                    v.deinit(self.gpa);
                    return e;
                };
            }
            try self.expect(.rparen);
            return .{ .list = try items.toOwnedSlice(self.gpa) };
        },
        .lbracket => {
            var items: std.ArrayList(Value) = .empty;
            errdefer {
                for (items.items) |*v| v.deinit(self.gpa);
                items.deinit(self.gpa);
            }
            while (!self.peekIs(.rbracket) and !self.peekIs(.eof)) {
                var v = try self.parsePipe();
                items.append(self.gpa, v) catch |e| {
                    v.deinit(self.gpa);
                    return e;
                };
                if (!self.peekIs(.comma)) break;
                _ = self.bump();
            }
            try self.expect(.rbracket);
            return .{ .list = try items.toOwnedSlice(self.gpa) };
        },
        .ident => {
            if (self.peekIs(.lparen)) {
                var args = try self.parseCallArgs();
                defer args.deinit(self.gpa);
                return calls.eval(self, t.text, &args, ln);
            }
            return self.resolve(t.text, ln);
        },
        else => {
            try self.diag.set(self.gpa, "line {d}: unexpected token {f}", .{ ln, t });
            return error.Syntax;
        },
    }
}

const selector_words = [_][]const u8{
    "vertical", "horizontal", "top_rim",   "bottom_rim", "outer_rim", "rim",            "sharp", "boundary",
    "all",      "top",        "bottom",    "front",      "back",      "left",           "right", "sides",
    "side",     "x",          "y",         "z",          "min",       "center",         "mid",   "max",
    "vert",     "horiz",      "top_edges", "bot_rim",    "rims",      "top_and_bottom",
};
fn resolve(self: *Evaluator, id: []const u8, ln: usize) Error!Value {
    const eq = std.mem.eql;
    if (eq(u8, id, "true") or eq(u8, id, "True")) return .{ .boolean = true };
    if (eq(u8, id, "false") or eq(u8, id, "False")) return .{ .boolean = false };
    if (eq(u8, id, "pi") or eq(u8, id, "PI")) return .{ .num = std.math.pi };
    for (self.vars.items) |*v| if (eq(u8, v.name, id)) return v.value.clone(self.gpa);
    if (self.scene.getPart(id)) |m| return .{ .mesh = try m.clone(self.gpa) };
    for (selector_words) |w| if (eq(u8, w, id)) return .{ .str = id };
    try self.diag.set(self.gpa, "line {d}: unknown identifier '{s}'", .{ ln, id });
    return error.Unknown;
}

/// 解析 `(...)` 中的参数，结果归调用方所有。
fn parseCallArgs(self: *Evaluator) Error!Args {
    try self.expect(.lparen);
    var args: Args = .{};
    errdefer args.deinit(self.gpa);
    while (!self.peekIs(.rparen) and !self.peekIs(.eof)) {
        if (self.peekIs(.ident) and self.nextIs(.eq)) {
            const k = self.bump().text;
            _ = self.bump();
            var v = try self.parsePipe();
            args.kw.append(self.gpa, .{ .name = k, .value = v }) catch |e| {
                v.deinit(self.gpa);
                return e;
            };
        } else {
            var v = try self.parsePipe();
            args.pos.append(self.gpa, v) catch |e| {
                v.deinit(self.gpa);
                return e;
            };
        }
        if (!self.peekIs(.comma)) break;
        _ = self.bump();
    }
    try self.expect(.rparen);
    return args;
}
