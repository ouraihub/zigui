//! Decodes a WebAssembly 2.0 binary module without vector instructions (spec §5.5) and
//! validates everything outside function bodies (§3.4). Function bodies are compiled by
//! `compile.zig` once every section is known.
const std = @import("std");
const types = @import("types.zig");
const Reader = @import("reader.zig").Reader;
const compile = @import("compile.zig");
const Allocator = std.mem.Allocator;
const ValType = types.ValType;

/// `Malformed`: not a binary module. `Invalid`: well-formed but fails validation.
/// `Unsupported`: a feature outside WebAssembly 2.0 without vectors.
/// `ImplementationLimit`: valid, but larger than this interpreter accepts.
pub const Error = Allocator.Error || error{ Malformed, Invalid, Unsupported, ImplementationLimit };

/// A constant expression (spec §3.3.10): one instruction.
pub const ConstExpr = union(enum) {
    value: struct { type: ValType, bits: u64 },
    ref_null: ValType,
    ref_func: u32,
    global: u32,
};

pub const ImportDesc = union(types.ExternKind) {
    func: u32,
    table: types.TableType,
    memory: types.MemoryType,
    global: types.GlobalType,
};

pub const Import = struct { module: []const u8, name: []const u8, desc: ImportDesc };
pub const Export = struct { name: []const u8, kind: types.ExternKind, index: u32 };
pub const Global = struct { type: types.GlobalType, init: ConstExpr };

pub const Elem = struct {
    type: ValType,
    init: []const ConstExpr,
    mode: union(enum) {
        passive,
        declarative,
        active: struct { table: u32, offset: ConstExpr },
    },
};

pub const Data = struct {
    bytes: []const u8,
    mode: union(enum) {
        passive,
        active: struct { memory: u32, offset: ConstExpr },
    },
};

/// Owns every slice through `arena`; immutable after `parse`, so instances may share it.
pub const Module = struct {
    arena: std.heap.ArenaAllocator,
    types: []const types.FuncType = &.{},
    imports: []const Import = &.{},
    /// Type index of every function, imported ones first.
    funcs: []const u32 = &.{},
    tables: []const types.TableType = &.{},
    memories: []const types.MemoryType = &.{},
    globals: []const types.GlobalType = &.{},
    /// Initializers of the defined globals, after the imported ones in `globals`.
    global_inits: []const ConstExpr = &.{},
    exports: []const Export = &.{},
    start: ?u32 = null,
    elems: []const Elem = &.{},
    datas: []const Data = &.{},
    codes: []const compile.Code = &.{},
    imported_funcs: u32 = 0,
    imported_tables: u32 = 0,
    imported_memories: u32 = 0,
    imported_globals: u32 = 0,

    pub fn deinit(m: *Module) void {
        m.arena.deinit();
        m.* = undefined;
    }

    pub fn funcType(m: *const Module, index: u32) types.FuncType {
        return m.types[m.funcs[index]];
    }

    pub fn findExport(m: *const Module, name: []const u8) ?Export {
        for (m.exports) |e| if (std.mem.eql(u8, e.name, name)) return e;
        return null;
    }
};

const Section = enum(u8) {
    custom = 0,
    type = 1,
    import = 2,
    function = 3,
    table = 4,
    memory = 5,
    global = 6,
    @"export" = 7,
    start = 8,
    element = 9,
    code = 10,
    data = 11,
    data_count = 12,

    /// Position in the required section order (spec §5.5.2).
    fn rank(s: Section) u8 {
        return switch (s) {
            .data_count => 10,
            .code => 11,
            .data => 12,
            else => @backingInt(s),
        };
    }
};

/// Copies `bytes`; the result owns everything it references.
pub fn parse(gpa: Allocator, bytes: []const u8) Error!Module {
    var m: Module = .{ .arena = .init(gpa) };
    errdefer m.arena.deinit();
    var p: Parser = .{ .a = m.arena.allocator(), .m = &m };
    try p.module(try p.a.dupe(u8, bytes));
    return m;
}

const Parser = struct {
    a: Allocator,
    m: *Module,
    funcs: std.ArrayList(u32) = .empty,
    tables: std.ArrayList(types.TableType) = .empty,
    memories: std.ArrayList(types.MemoryType) = .empty,
    globals: std.ArrayList(types.GlobalType) = .empty,
    /// Functions a `ref.func` may name (spec §3.4.10, C.refs).
    refs: std.DynamicBitSetUnmanaged = .{},
    data_count: ?u32 = null,
    bodies: []const []const u8 = &.{},

    fn module(p: *Parser, bytes: []const u8) Error!void {
        var r: Reader = .{ .bytes = bytes };
        const magic = r.take(4) catch return error.Malformed;
        if (!std.mem.eql(u8, magic, "\x00asm")) return error.Malformed;
        if ((r.fixed(u32) catch return error.Malformed) != 1) return error.Malformed;
        var last: u8 = 0;
        while (!r.done()) {
            const id = std.enums.fromInt(Section, try r.byte()) orelse return error.Malformed;
            const size = try r.uleb(u32);
            var s: Reader = .{ .bytes = try r.take(size) };
            if (id != .custom) {
                if (id.rank() <= last) return error.Malformed;
                last = id.rank();
            }
            try p.section(id, &s);
            if (!s.done()) return error.Malformed;
        }
        const m = p.m;
        m.funcs = p.funcs.items;
        m.tables = p.tables.items;
        m.memories = p.memories.items;
        m.globals = p.globals.items;
        if (p.bodies.len != m.funcs.len - m.imported_funcs) return error.Malformed;
        if (p.data_count) |n| if (n != m.datas.len) return error.Malformed;
        const codes = try p.a.alloc(compile.Code, p.bodies.len);
        for (p.bodies, codes, 0..) |body, *code, i| {
            const index: u32 = @intCast(m.imported_funcs + i);
            code.* = try compile.function(p.a, m, &p.refs, p.data_count != null, index, body);
        }
        m.codes = codes;
    }

    fn section(p: *Parser, id: Section, r: *Reader) Error!void {
        const m = p.m;
        switch (id) {
            .custom => {
                _ = try r.name();
                _ = try r.take(r.remaining());
            },
            .type => {
                const list = try p.a.alloc(types.FuncType, try r.count());
                for (list) |*t| {
                    if (try r.byte() != 0x60) return error.Malformed;
                    t.* = .{ .params = try p.valTypes(r), .results = try p.valTypes(r) };
                }
                m.types = list;
            },
            .import => {
                const list = try p.a.alloc(Import, try r.count());
                for (list) |*imp| {
                    imp.* = .{ .module = try r.name(), .name = try r.name(), .desc = undefined };
                    imp.desc = switch (try r.byte()) {
                        0 => blk: {
                            const t = try p.typeIndex(r);
                            try p.funcs.append(p.a, t);
                            m.imported_funcs += 1;
                            break :blk .{ .func = t };
                        },
                        1 => blk: {
                            const t = try tableType(r);
                            try p.tables.append(p.a, t);
                            m.imported_tables += 1;
                            break :blk .{ .table = t };
                        },
                        2 => blk: {
                            const t = try memoryType(r);
                            try p.memories.append(p.a, t);
                            m.imported_memories += 1;
                            break :blk .{ .memory = t };
                        },
                        3 => blk: {
                            const t = try globalType(r);
                            try p.globals.append(p.a, t);
                            m.imported_globals += 1;
                            break :blk .{ .global = t };
                        },
                        else => return error.Malformed,
                    };
                }
                m.imports = list;
            },
            .function => {
                const n = try r.count();
                for (0..n) |_| try p.funcs.append(p.a, try p.typeIndex(r));
            },
            .table => {
                const n = try r.count();
                for (0..n) |_| try p.tables.append(p.a, try tableType(r));
            },
            .memory => {
                const n = try r.count();
                for (0..n) |_| try p.memories.append(p.a, try memoryType(r));
            },
            .global => {
                const n = try r.count();
                const inits = try p.a.alloc(ConstExpr, n);
                for (inits) |*init| {
                    const t = try globalType(r);
                    init.* = try p.constExpr(r, t.val);
                    try p.globals.append(p.a, t);
                }
                m.global_inits = inits;
            },
            .@"export" => try p.exports(r),
            .start => {
                const f = try r.uleb(u32);
                if (f >= p.funcs.items.len) return error.Invalid;
                const t = m.types[p.funcs.items[f]];
                if (t.params.len != 0 or t.results.len != 0) return error.Invalid;
                m.start = f;
            },
            .element => try p.elements(r),
            .data_count => p.data_count = try r.uleb(u32),
            .code => {
                const list = try p.a.alloc([]const u8, try r.count());
                for (list) |*body| body.* = try r.take(try r.uleb(u32));
                p.bodies = list;
            },
            .data => try p.datas(r),
        }
        if (p.memories.items.len > 1) return error.Invalid;
    }

    fn exports(p: *Parser, r: *Reader) Error!void {
        const m = p.m;
        try p.ensureRefs();
        const list = try p.a.alloc(Export, try r.count());
        for (list, 0..) |*e, i| {
            const name = try r.name();
            const kind = std.enums.fromInt(types.ExternKind, try r.byte()) orelse
                return error.Malformed;
            const index = try r.uleb(u32);
            const limit = switch (kind) {
                .func => p.funcs.items.len,
                .table => p.tables.items.len,
                .memory => p.memories.items.len,
                .global => p.globals.items.len,
            };
            if (index >= limit) return error.Invalid;
            if (kind == .func) p.refs.set(index);
            for (list[0..i]) |prev| if (std.mem.eql(u8, prev.name, name)) return error.Invalid;
            e.* = .{ .name = name, .kind = kind, .index = index };
        }
        m.exports = list;
    }

    fn elements(p: *Parser, r: *Reader) Error!void {
        try p.ensureRefs();
        const list = try p.a.alloc(Elem, try r.count());
        for (list) |*e| {
            const flags = try r.uleb(u32);
            if (flags > 7) return error.Malformed;
            const passive_or_decl = flags & 1 != 0;
            const explicit_table = flags & 2 != 0;
            const uses_exprs = flags & 4 != 0;
            e.* = .{ .type = .funcref, .init = &.{}, .mode = .passive };
            if (!passive_or_decl) {
                const table = if (explicit_table) try r.uleb(u32) else 0;
                if (table >= p.tables.items.len) return error.Invalid;
                e.mode = .{ .active = .{ .table = table, .offset = try p.constExpr(r, .i32) } };
            } else e.mode = if (explicit_table) .declarative else .passive;
            if (passive_or_decl or explicit_table) {
                if (uses_exprs) {
                    e.type = try refType(r);
                } else if (try r.byte() != 0) return error.Malformed;
            }
            const init = try p.a.alloc(ConstExpr, try r.count());
            for (init) |*item| {
                if (uses_exprs) {
                    item.* = try p.constExpr(r, e.type);
                } else {
                    const f = try r.uleb(u32);
                    if (f >= p.funcs.items.len) return error.Invalid;
                    item.* = .{ .ref_func = f };
                }
                if (item.* == .ref_func) p.refs.set(item.ref_func);
            }
            e.init = init;
            if (e.mode == .active and p.tables.items[e.mode.active.table].elem != e.type)
                return error.Invalid;
        }
        p.m.elems = list;
    }

    fn datas(p: *Parser, r: *Reader) Error!void {
        const list = try p.a.alloc(Data, try r.count());
        for (list) |*d| {
            const flags = try r.uleb(u32);
            d.mode = switch (flags) {
                0, 2 => blk: {
                    const memory = if (flags == 2) try r.uleb(u32) else 0;
                    if (memory >= p.memories.items.len) return error.Invalid;
                    break :blk .{ .active = .{
                        .memory = memory,
                        .offset = try p.constExpr(r, .i32),
                    } };
                },
                1 => .passive,
                else => return error.Malformed,
            };
            d.bytes = try r.take(try r.uleb(u32));
        }
        p.m.datas = list;
    }

    fn ensureRefs(p: *Parser) Error!void {
        if (p.refs.bit_length < p.funcs.items.len)
            try p.refs.resize(p.a, p.funcs.items.len, false);
    }

    fn typeIndex(p: *Parser, r: *Reader) Error!u32 {
        const t = try r.uleb(u32);
        if (t >= p.m.types.len) return error.Invalid;
        return t;
    }

    fn valTypes(p: *Parser, r: *Reader) Error![]const ValType {
        const list = try p.a.alloc(ValType, try r.count());
        for (list) |*t| t.* = try valType(r);
        return list;
    }

    /// Spec §3.3.10: one constant instruction of type `want`, then `end`. Only imported,
    /// immutable globals are visible, as in WebAssembly 2.0.
    fn constExpr(p: *Parser, r: *Reader, want: ValType) Error!ConstExpr {
        const op = try r.byte();
        const expr: ConstExpr = switch (op) {
            0x41 => .{ .value = .{ .type = .i32, .bits = @as(u32, @bitCast(try r.sleb(i32))) } },
            0x42 => .{ .value = .{ .type = .i64, .bits = @bitCast(try r.sleb(i64)) } },
            0x43 => .{ .value = .{ .type = .f32, .bits = try r.fixed(u32) } },
            0x44 => .{ .value = .{ .type = .f64, .bits = try r.fixed(u64) } },
            0xd0 => .{ .ref_null = try refType(r) },
            0xd2 => blk: {
                const f = try r.uleb(u32);
                if (f >= p.funcs.items.len) return error.Invalid;
                try p.ensureRefs();
                p.refs.set(f);
                break :blk .{ .ref_func = f };
            },
            0x23 => blk: {
                const g = try r.uleb(u32);
                if (g >= p.m.imported_globals or p.globals.items[g].mutable) return error.Invalid;
                break :blk .{ .global = g };
            },
            0x0b => return error.Invalid, // no value
            0x00...0x0a, 0x0c...0x11, 0x1a...0x1c, 0x20...0x22, 0x24...0x40, 0x45...0xc4, 0xd1, 0xfc => {
                return error.Invalid; // a known instruction that is not constant
            },
            else => return error.Malformed,
        };
        const got: ValType = switch (expr) {
            .value => |v| v.type,
            .ref_null => |t| t,
            .ref_func => .funcref,
            .global => |g| p.globals.items[g].val,
        };
        if (got != want) return error.Invalid;
        if (try r.byte() != 0x0b) return error.Invalid; // a second value or a non-constant
        return expr;
    }
};

pub fn valType(r: *Reader) Error!ValType {
    const b = try r.byte();
    // `(ref null ht)` and `(ref ht)` belong to the function-references proposal.
    if (b == 0x63 or b == 0x64) return error.Unsupported;
    return std.enums.fromInt(ValType, b) orelse error.Malformed;
}

pub fn refType(r: *Reader) Error!ValType {
    const t = try valType(r);
    if (!t.isRef()) return error.Malformed;
    return t;
}

fn limits(r: *Reader) Error!types.Limits {
    return switch (try r.byte()) {
        0 => .{ .min = try r.uleb(u32) },
        1 => blk: {
            const l: types.Limits = .{ .min = try r.uleb(u32), .max = try r.uleb(u32) };
            if (l.min > l.max.?) return error.Invalid;
            break :blk l;
        },
        else => error.Malformed,
    };
}

fn tableType(r: *Reader) Error!types.TableType {
    const elem = try refType(r);
    return .{ .elem = elem, .limits = try limits(r) };
}

fn memoryType(r: *Reader) Error!types.MemoryType {
    const l = try limits(r);
    if (l.min > types.max_pages) return error.Invalid;
    if (l.max) |max| if (max > types.max_pages) return error.Invalid;
    return .{ .limits = l };
}

fn globalType(r: *Reader) Error!types.GlobalType {
    const val = try valType(r);
    return switch (try r.byte()) {
        0 => .{ .val = val, .mutable = false },
        1 => .{ .val = val, .mutable = true },
        else => error.Malformed,
    };
}
