//! Validates one function body (spec §3.3, algorithm of appendix A.3) and compiles it in the
//! same pass into flat instructions whose branches name their final pc and stack movement.
const std = @import("std");
const types = @import("types.zig");
const ops = @import("ops.zig");
const Reader = @import("reader.zig").Reader;
const module_mod = @import("module.zig");
const compile_ops = @import("compile_ops.zig");
const Allocator = std.mem.Allocator;
const ValType = types.ValType;
const Error = module_mod.Error;

/// The compiled form of a defined function, owned by its module's arena.
pub const Code = struct {
    insts: []const ops.Inst,
    targets: []const ops.Target,
    /// Parameters first, then declared locals.
    locals: []const ValType,
    params: u32,
    results: u32,
    /// The deepest operand stack the body can reach, above its locals.
    max_height: u32,
};

/// Declared locals in one function, beyond which a module is rejected as too large.
pub const max_locals = 50_000;

const Kind = enum { block, loop, @"if", @"else", function };

const Fixup = union(enum) { inst: u32, target: u32 };

const Frame = struct {
    kind: Kind,
    params: []const ValType,
    results: []const ValType,
    height: u32,
    unreachable_: bool = false,
    /// Branch destination of a loop; other frames resolve at `end`.
    start: u32 = 0,
    fixups: std.ArrayList(Fixup) = .empty,
    /// The `br_unless` of an `if`, patched at `else` or `end`.
    cond: ?u32 = null,

    fn labelTypes(f: *const Frame) []const ValType {
        return if (f.kind == .loop) f.params else f.results;
    }
};

pub fn function(
    a: Allocator,
    m: *const module_mod.Module,
    refs: *const std.DynamicBitSetUnmanaged,
    has_data_count: bool,
    index: u32,
    body: []const u8,
) Error!Code {
    const ft = m.types[m.funcs[index]];
    var r: Reader = .{ .bytes = body };
    var locals: std.ArrayList(ValType) = .empty;
    try locals.appendSlice(a, ft.params);
    // Count every group before allocating, so an overflowing total is malformed rather
    // than an early implementation limit.
    var declared: u64 = 0;
    const groups = try r.count();
    const start = r.pos;
    for (0..groups) |_| {
        declared += try r.uleb(u32);
        if (declared > std.math.maxInt(u32)) return error.Malformed;
        _ = try module_mod.valType(&r);
    }
    if (declared > max_locals) return error.ImplementationLimit;
    r.pos = start;
    for (0..groups) |_| {
        const n = try r.uleb(u32);
        try locals.appendNTimes(a, try module_mod.valType(&r), n);
    }
    var c: Compiler = .{
        .a = a,
        .m = m,
        .refs = refs,
        .has_data_count = has_data_count,
        .locals = locals.items,
    };
    try c.frames.append(a, .{ .kind = .function, .params = &.{}, .results = ft.results, .height = 0 });
    try c.body(&r);
    if (!r.done()) return error.Malformed;
    return .{
        .insts = c.insts.items,
        .targets = c.targets.items,
        .locals = locals.items,
        .params = @intCast(ft.params.len),
        .results = @intCast(ft.results.len),
        .max_height = c.max_height,
    };
}

const Compiler = struct {
    a: Allocator,
    m: *const module_mod.Module,
    refs: *const std.DynamicBitSetUnmanaged,
    has_data_count: bool,
    locals: []const ValType,
    /// Null is the unknown type of unreachable code.
    stack: std.ArrayList(?ValType) = .empty,
    frames: std.ArrayList(Frame) = .empty,
    insts: std.ArrayList(ops.Inst) = .empty,
    targets: std.ArrayList(ops.Target) = .empty,
    max_height: u32 = 0,

    pub fn emit(c: *Compiler, inst: ops.Inst) Error!void {
        try c.insts.append(c.a, inst);
    }

    fn pc(c: *const Compiler) u32 {
        return @intCast(c.insts.items.len);
    }

    pub fn push(c: *Compiler, t: ?ValType) Error!void {
        try c.stack.append(c.a, t);
        c.max_height = @max(c.max_height, @as(u32, @intCast(c.stack.items.len)));
    }

    fn pushAll(c: *Compiler, list: []const ValType) Error!void {
        for (list) |t| try c.push(t);
    }

    fn top(c: *Compiler) *Frame {
        return &c.frames.items[c.frames.items.len - 1];
    }

    pub fn pop(c: *Compiler) Error!?ValType {
        const f = c.top();
        if (c.stack.items.len == f.height) {
            if (f.unreachable_) return null;
            return error.Invalid;
        }
        return c.stack.pop().?;
    }

    pub fn expect(c: *Compiler, want: ValType) Error!void {
        const got = try c.pop();
        if (got != null and got.? != want) return error.Invalid;
    }

    pub fn expectAll(c: *Compiler, list: []const ValType) Error!void {
        var i = list.len;
        while (i > 0) {
            i -= 1;
            try c.expect(list[i]);
        }
    }

    fn unreachable_(c: *Compiler) void {
        const f = c.top();
        c.stack.shrinkRetainingCapacity(f.height);
        f.unreachable_ = true;
    }

    fn label(c: *Compiler, r: *Reader) Error!*Frame {
        const depth = try r.uleb(u32);
        if (depth >= c.frames.items.len) return error.Invalid;
        return &c.frames.items[c.frames.items.len - 1 - depth];
    }

    /// A branch to `f`: its target, or a fixup the frame's `end` resolves.
    fn target(c: *Compiler, f: *Frame, fixup: Fixup) Error!ops.Target {
        const keep: u32 = @intCast(f.labelTypes().len);
        if (f.kind == .loop) return .{ .pc = f.start, .keep = keep, .height = f.height };
        try f.fixups.append(c.a, fixup);
        return .{ .pc = 0, .keep = keep, .height = f.height };
    }

    fn branch(c: *Compiler, op: u16, f: *Frame) Error!void {
        const t = try c.target(f, .{ .inst = c.pc() });
        try c.emit(.{ .op = op, .a = t.pc, .b = @as(u64, t.keep) << 32 | t.height });
    }

    fn blockType(c: *Compiler, r: *Reader) Error!types.FuncType {
        if (r.pos >= r.bytes.len) return error.Malformed;
        const first = r.bytes[r.pos];
        if (first == 0x40) {
            r.pos += 1;
            return .{ .params = &.{}, .results = &.{} };
        }
        if (std.enums.fromInt(ValType, first)) |t| {
            r.pos += 1;
            const one = try c.a.alloc(ValType, 1);
            one[0] = t;
            return .{ .params = &.{}, .results = one };
        }
        const index = try r.sleb(i33);
        if (index < 0) return error.Malformed;
        if (index >= c.m.types.len) return error.Invalid;
        return c.m.types[@intCast(index)];
    }

    fn open(c: *Compiler, kind: Kind, ft: types.FuncType) Error!void {
        try c.expectAll(ft.params);
        const height: u32 = @intCast(c.stack.items.len);
        try c.frames.append(c.a, .{
            .kind = kind,
            .params = ft.params,
            .results = ft.results,
            .height = height,
            .start = c.pc(),
        });
        try c.pushAll(ft.params);
    }

    /// Pops the top frame after checking its results and resolves branches to here.
    fn close(c: *Compiler) Error!Frame {
        const f = c.top().*;
        try c.expectAll(f.results);
        if (c.stack.items.len != f.height) return error.Invalid;
        _ = c.frames.pop();
        const here = c.pc();
        for (f.fixups.items) |fix| switch (fix) {
            .inst => |i| c.insts.items[i].a = here,
            .target => |i| c.targets.items[i].pc = here,
        };
        return f;
    }

    fn body(c: *Compiler, r: *Reader) Error!void {
        while (c.frames.items.len > 0) {
            const byte = try r.byte();
            const code: u16 = if (byte == 0xfc) blk: {
                const sub = try r.uleb(u32);
                if (sub > 17) return error.Unsupported;
                break :blk 0x100 + @as(u16, @intCast(sub));
            } else byte;
            try c.instruction(r, code);
        }
    }

    fn instruction(c: *Compiler, r: *Reader, code: u16) Error!void {
        if (ops.numeric(code)) |sig| {
            try c.expectAll(sig.in);
            try c.emit(.{ .op = code });
            return c.push(sig.out);
        }
        if (ops.memoryAccess(code)) |access| return compile_ops.memoryAccess(c, r, code, access);
        switch (code) {
            0x00 => {
                try c.emit(.{ .op = ops.@"unreachable" });
                c.unreachable_();
            },
            0x01 => {},
            0x02 => try c.open(.block, try c.blockType(r)),
            0x03 => try c.open(.loop, try c.blockType(r)),
            0x04 => {
                const ft = try c.blockType(r);
                try c.expect(.i32);
                const at = c.pc();
                try c.emit(.{ .op = ops.br_unless });
                try c.open(.@"if", ft);
                c.top().cond = at;
            },
            0x05 => {
                const f = c.top();
                if (f.kind != .@"if") return error.Invalid;
                try c.expectAll(f.results);
                if (c.stack.items.len != f.height) return error.Invalid;
                // The then-branch jumps over the else-branch to the shared end.
                try f.fixups.append(c.a, .{ .inst = c.pc() });
                const keep: u64 = f.results.len;
                try c.emit(.{ .op = ops.br, .b = keep << 32 | f.height });
                c.insts.items[f.cond.?].a = c.pc();
                f.cond = null;
                f.kind = .@"else";
                f.unreachable_ = false;
                try c.pushAll(f.params);
            },
            0x0b => {
                const f = try c.close();
                if (f.cond) |at| {
                    if (!types.FuncType.eql(
                        .{ .params = f.params, .results = &.{} },
                        .{ .params = f.results, .results = &.{} },
                    )) return error.Invalid;
                    c.insts.items[at].a = c.pc();
                }
                if (f.kind == .function) {
                    try c.emit(.{ .op = ops.ret, .a = @intCast(f.results.len) });
                } else try c.pushAll(f.results);
            },
            0x0c => {
                const f = try c.label(r);
                try c.expectAll(f.labelTypes());
                try c.branch(ops.br, f);
                c.unreachable_();
            },
            0x0d => {
                try c.expect(.i32);
                const f = try c.label(r);
                try c.expectAll(f.labelTypes());
                try c.pushAll(f.labelTypes());
                try c.branch(ops.br_if, f);
            },
            0x0e => try c.brTable(r),
            0x0f => {
                const results = c.frames.items[0].results;
                try c.expectAll(results);
                try c.emit(.{ .op = ops.ret, .a = @intCast(results.len) });
                c.unreachable_();
            },
            0x10 => {
                const f = try r.uleb(u32);
                if (f >= c.m.funcs.len) return error.Invalid;
                const ft = c.m.funcType(f);
                try c.expectAll(ft.params);
                try c.emit(.{ .op = ops.call, .a = f });
                try c.pushAll(ft.results);
            },
            0x11 => {
                const ty = try r.uleb(u32);
                const tbl = try r.uleb(u32);
                if (ty >= c.m.types.len) return error.Invalid;
                if (tbl >= c.m.tables.len or c.m.tables[tbl].elem != .funcref)
                    return error.Invalid;
                try c.expect(.i32);
                try c.expectAll(c.m.types[ty].params);
                try c.emit(.{ .op = ops.call_indirect, .a = ty, .b = tbl });
                try c.pushAll(c.m.types[ty].results);
            },
            0x1a => {
                _ = try c.pop();
                try c.emit(.{ .op = ops.drop });
            },
            0x1b => {
                try c.expect(.i32);
                const x = try c.pop();
                const y = try c.pop();
                if ((x != null and x.?.isRef()) or (y != null and y.?.isRef()))
                    return error.Invalid;
                if (x != null and y != null and x.? != y.?) return error.Invalid;
                try c.emit(.{ .op = ops.select });
                try c.push(x orelse y);
            },
            0x1c => {
                if (try r.uleb(u32) != 1) return error.Invalid;
                const t = try module_mod.valType(r);
                try c.expect(.i32);
                try c.expect(t);
                try c.expect(t);
                try c.emit(.{ .op = ops.select });
                try c.push(t);
            },
            0x20...0x24 => try compile_ops.variable(c, r, code),
            0x25, 0x26, ops.table_init, ops.elem_drop, ops.table_copy, ops.table_grow, ops.table_size, ops.table_fill => try compile_ops.tableOp(c, r, code),
            0x3f, 0x40, ops.memory_init, ops.data_drop, ops.memory_copy, ops.memory_fill => try compile_ops.memory(c, r, code),
            0x41 => try c.constant(.i32, @as(u32, @bitCast(try r.sleb(i32)))),
            0x42 => try c.constant(.i64, @bitCast(try r.sleb(i64))),
            0x43 => try c.constant(.f32, try r.fixed(u32)),
            0x44 => try c.constant(.f64, try r.fixed(u64)),
            0xd0...0xd2 => try compile_ops.reference(c, r, code),
            0xfd => return error.Unsupported, // vector instructions
            else => return error.Malformed,
        }
    }

    fn brTable(c: *Compiler, r: *Reader) Error!void {
        try c.expect(.i32);
        const n = try r.count();
        const first: u32 = @intCast(c.targets.items.len);
        const depths = try c.a.alloc(u32, n + 1);
        for (depths) |*d| d.* = try r.uleb(u32);
        for (depths) |d| if (d >= c.frames.items.len) return error.Invalid;
        const default = &c.frames.items[c.frames.items.len - 1 - depths[n]];
        const arity = default.labelTypes().len;
        for (depths) |d| {
            const f = &c.frames.items[c.frames.items.len - 1 - d];
            const want = f.labelTypes();
            if (want.len != arity) return error.Invalid;
            // Pop and push back the actual values, keeping unknowns unknown (A.3).
            const saved = try c.a.alloc(?ValType, want.len);
            var i = want.len;
            while (i > 0) {
                i -= 1;
                const got = try c.pop();
                if (got != null and got.? != want[i]) return error.Invalid;
                saved[i] = got;
            }
            for (saved) |t| try c.push(t);
            const index: u32 = @intCast(c.targets.items.len);
            try c.targets.append(c.a, try c.target(f, .{ .target = index }));
        }
        try c.expectAll(default.labelTypes());
        try c.emit(.{ .op = ops.br_table, .a = first, .b = n + 1 });
        c.unreachable_();
    }

    pub fn constant(c: *Compiler, t: ValType, bits: u64) Error!void {
        try c.push(t);
        try c.emit(.{ .op = ops.@"const", .b = bits });
    }
};
