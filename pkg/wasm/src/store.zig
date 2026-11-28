//! Runtime objects (spec §4.2) and instantiation (§4.5.4). A `Store` owns every instance,
//! function, table, memory and global created through it; they live until `deinit`.
//! One thread uses a store at a time.
const std = @import("std");
const types = @import("types.zig");
const module_mod = @import("module.zig");
const Code = @import("compile.zig").Code;
const exec = @import("exec.zig");
const Allocator = std.mem.Allocator;
const Module = module_mod.Module;
const Trap = types.Trap;

/// Called with the store and the calling instance (null when invoked directly); `args` and
/// `results` match the function's type. Returning an error traps the caller.
pub const HostFn = *const fn (
    ctx: ?*anyopaque,
    caller: Caller,
    args: []const u64,
    results: []u64,
) Trap!void;

pub const Caller = struct {
    store: *Store,
    instance: ?*Instance,

    /// The calling instance's memory, for reading arguments and writing results.
    pub fn memory(c: Caller) ?*Memory {
        const i = c.instance orelse return null;
        return i.memory;
    }
};

pub const Func = struct {
    type: types.FuncType,
    impl: union(enum) {
        wasm: struct { instance: *Instance, code: *const Code },
        host: struct { ctx: ?*anyopaque, call: HostFn },
    },

    /// The slot value of a reference to this function.
    pub fn ref(f: *const Func) u64 {
        return @intFromPtr(f);
    }

    pub fn fromRef(r: u64) *const Func {
        return @ptrFromInt(r);
    }
};

pub const Memory = struct {
    bytes: []u8 = &.{},
    limits: types.Limits,

    pub fn pages(m: *const Memory) u32 {
        return @intCast(m.bytes.len / types.page_size);
    }

    /// `len` bytes at `addr`, or null when any of them is out of bounds.
    pub fn slice(m: *const Memory, addr: u64, len: u64) ?[]u8 {
        if (addr > m.bytes.len or len > m.bytes.len - addr) return null;
        return m.bytes[@intCast(addr)..][0..@intCast(len)];
    }
};

pub const Table = struct {
    elems: []u64 = &.{},
    type: types.TableType,
};

pub const Global = struct {
    type: types.GlobalType,
    value: u64,
};

pub const Extern = union(types.ExternKind) {
    func: *Func,
    table: *Table,
    memory: *Memory,
    global: *Global,
};

pub const Instance = struct {
    module: *const Module,
    funcs: []*Func,
    tables: []*Table,
    memory: ?*Memory,
    globals: []*Global,
    /// Element and data segments; a dropped segment is empty.
    elems: [][]const u64,
    datas: [][]const u8,

    pub fn exportOf(i: *const Instance, name: []const u8) ?Extern {
        const e = i.module.findExport(name) orelse return null;
        return switch (e.kind) {
            .func => .{ .func = i.funcs[e.index] },
            .table => .{ .table = i.tables[e.index] },
            .memory => .{ .memory = i.memory.? },
            .global => .{ .global = i.globals[e.index] },
        };
    }

    pub fn func(i: *const Instance, name: []const u8) ?*Func {
        const e = i.exportOf(name) orelse return null;
        return if (e == .func) e.func else null;
    }
};

/// Resource limits applied to every call made through the store.
pub const Limits = struct {
    /// Linear memory pages any memory may grow to, below its own maximum.
    max_memory_pages: u32 = types.max_pages,
    max_table_elems: u32 = 10_000_000,
    /// Operand and local slots shared by all active frames.
    stack_slots: u32 = 1 << 18,
    max_frames: u32 = 16 * 1024,
};

pub const InstantiateError = Allocator.Error || Trap || error{ Unlinkable, ResourceLimit };

/// Resolves one import, or returns null when nothing of that name is provided.
pub const Resolver = struct {
    ctx: ?*anyopaque,
    resolve: *const fn (ctx: ?*anyopaque, module: []const u8, name: []const u8) ?Extern,
};

pub const Store = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    limits: Limits,
    /// Instructions left before `error.OutOfFuel`; null is unmetered.
    fuel: ?u64 = null,
    memories: std.ArrayList(*Memory) = .empty,
    tables: std.ArrayList(*Table) = .empty,
    /// Operand and local slots for every active frame; allocated once at `init`.
    stack: []u64,
    sp: u32 = 0,
    frames: []exec.Frame,
    depth: u32 = 0,

    pub fn init(gpa: Allocator, limits: Limits) Allocator.Error!Store {
        const stack = try gpa.alloc(u64, limits.stack_slots);
        errdefer gpa.free(stack);
        return .{
            .gpa = gpa,
            .arena = .init(gpa),
            .limits = limits,
            .stack = stack,
            .frames = try gpa.alloc(exec.Frame, limits.max_frames),
        };
    }

    pub fn deinit(s: *Store) void {
        for (s.memories.items) |m| s.gpa.free(m.bytes);
        for (s.tables.items) |t| s.gpa.free(t.elems);
        s.memories.deinit(s.gpa);
        s.tables.deinit(s.gpa);
        s.gpa.free(s.frames);
        s.gpa.free(s.stack);
        s.arena.deinit();
        s.* = undefined;
    }

    pub fn hostFunc(
        s: *Store,
        t: types.FuncType,
        ctx: ?*anyopaque,
        call_fn: HostFn,
    ) Allocator.Error!*Func {
        const a = s.arena.allocator();
        const f = try a.create(Func);
        f.* = .{
            .type = .{
                .params = try a.dupe(types.ValType, t.params),
                .results = try a.dupe(types.ValType, t.results),
            },
            .impl = .{ .host = .{ .ctx = ctx, .call = call_fn } },
        };
        return f;
    }

    pub fn memory(s: *Store, limits: types.Limits) (Allocator.Error || error{ResourceLimit})!*Memory {
        if (limits.min > @min(s.limits.max_memory_pages, limits.max orelse types.max_pages))
            return error.ResourceLimit;
        const len = std.math.mul(usize, limits.min, types.page_size) catch
            return error.ResourceLimit;
        const m = try s.arena.allocator().create(Memory);
        m.* = .{ .limits = limits };
        try s.memories.append(s.gpa, m);
        m.bytes = try s.gpa.alloc(u8, len);
        @memset(m.bytes, 0);
        return m;
    }

    pub fn table(
        s: *Store,
        t: types.TableType,
        initial: u64,
    ) (Allocator.Error || error{ResourceLimit})!*Table {
        if (t.limits.min > s.limits.max_table_elems or t.limits.min > (t.limits.max orelse
            std.math.maxInt(u32))) return error.ResourceLimit;
        const tb = try s.arena.allocator().create(Table);
        tb.* = .{ .type = t };
        try s.tables.append(s.gpa, tb);
        tb.elems = try s.gpa.alloc(u64, t.limits.min);
        @memset(tb.elems, initial);
        return tb;
    }

    pub fn global(s: *Store, t: types.GlobalType, value: u64) Allocator.Error!*Global {
        const g = try s.arena.allocator().create(Global);
        g.* = .{ .type = t, .value = value };
        return g;
    }

    /// Grows `m` by `delta` pages; returns the old size, or null when limits forbid it.
    pub fn growMemory(s: *Store, m: *Memory, delta: u32) ?u32 {
        const old = m.pages();
        const max = @min(m.limits.max orelse types.max_pages, s.limits.max_memory_pages);
        if (delta > max or old > max - delta) return null;
        const len = std.math.mul(usize, old + delta, types.page_size) catch return null;
        const bytes = s.gpa.realloc(m.bytes, len) catch return null;
        @memset(bytes[m.bytes.len..], 0);
        m.bytes = bytes;
        return old;
    }

    pub fn growTable(s: *Store, t: *Table, delta: u32, initial: u64) ?u32 {
        const old: u32 = @intCast(t.elems.len);
        const max = @min(t.type.limits.max orelse std.math.maxInt(u32), s.limits.max_table_elems);
        if (delta > max or old > max - delta) return null;
        const elems = s.gpa.realloc(t.elems, old + delta) catch return null;
        @memset(elems[old..], initial);
        t.elems = elems;
        return old;
    }

    /// Calls `f`; on a trap the store's stack is unwound and instance state is kept.
    pub fn call(s: *Store, f: *const Func, args: []const u64, results: []u64) Trap!void {
        return exec.call(s, f, args, results);
    }

    /// Spec §4.5.4. The module must outlive the store. A trap while applying segments or
    /// running the start function leaves the partly initialized instance in the store.
    pub fn instantiate(s: *Store, m: *const Module, imports: Resolver) InstantiateError!*Instance {
        const a = s.arena.allocator();
        const inst = try a.create(Instance);
        inst.* = .{
            .module = m,
            .funcs = try a.alloc(*Func, m.funcs.len),
            .tables = try a.alloc(*Table, m.tables.len),
            .memory = null,
            .globals = try a.alloc(*Global, m.globals.len),
            .elems = try a.alloc([]const u64, m.elems.len),
            .datas = try a.alloc([]const u8, m.datas.len),
        };
        var counts: [4]u32 = @splat(0);
        for (m.imports) |imp| {
            const ext = imports.resolve(imports.ctx, imp.module, imp.name) orelse
                return error.Unlinkable;
            if (std.meta.activeTag(ext) != std.meta.activeTag(imp.desc)) return error.Unlinkable;
            const k = &counts[@backingInt(std.meta.activeTag(imp.desc))];
            switch (imp.desc) {
                .func => |t| {
                    if (!ext.func.type.eql(m.types[t])) return error.Unlinkable;
                    inst.funcs[k.*] = ext.func;
                },
                .table => |t| {
                    const limits: types.Limits = .{
                        .min = @intCast(ext.table.elems.len),
                        .max = ext.table.type.limits.max,
                    };
                    if (ext.table.type.elem != t.elem or !limits.matches(t.limits))
                        return error.Unlinkable;
                    inst.tables[k.*] = ext.table;
                },
                .memory => |t| {
                    const limits: types.Limits = .{
                        .min = ext.memory.pages(),
                        .max = ext.memory.limits.max,
                    };
                    if (!limits.matches(t.limits)) return error.Unlinkable;
                    inst.memory = ext.memory;
                },
                .global => |t| {
                    if (ext.global.type.val != t.val or ext.global.type.mutable != t.mutable)
                        return error.Unlinkable;
                    inst.globals[k.*] = ext.global;
                },
            }
            k.* += 1;
        }
        for (m.imported_funcs..m.funcs.len, m.codes) |i, *code| {
            const f = try a.create(Func);
            f.* = .{ .type = m.funcType(@intCast(i)), .impl = .{ .wasm = .{ .instance = inst, .code = code } } };
            inst.funcs[i] = f;
        }
        for (m.imported_tables..m.tables.len) |i| inst.tables[i] = try s.table(m.tables[i], 0);
        if (m.imported_memories == 0 and m.memories.len == 1) {
            inst.memory = try s.memory(m.memories[0].limits);
        }
        for (m.imported_globals..m.globals.len, m.global_inits) |i, value_expr| {
            inst.globals[i] = try s.global(m.globals[i], constValue(inst, value_expr));
        }
        for (m.elems, inst.elems) |e, *out| {
            const refs = try a.alloc(u64, e.init.len);
            for (e.init, refs) |value_expr, *r| r.* = constValue(inst, value_expr);
            out.* = refs;
        }
        for (m.datas, inst.datas) |d, *out| out.* = d.bytes;
        for (m.elems, 0..) |e, i| switch (e.mode) {
            .passive => {},
            .declarative => inst.elems[i] = &.{},
            .active => |act| {
                const n: u32 = @intCast(inst.elems[i].len);
                try exec.tableInit(inst, act.table, @intCast(i), @truncate(constValue(inst, act.offset)), 0, n);
                inst.elems[i] = &.{};
            },
        };
        for (m.datas, 0..) |d, i| switch (d.mode) {
            .passive => {},
            .active => |act| {
                const n: u32 = @intCast(d.bytes.len);
                try exec.memoryInit(inst, @intCast(i), @truncate(constValue(inst, act.offset)), 0, n);
                inst.datas[i] = &.{};
            },
        };
        if (m.start) |f| try s.call(inst.funcs[f], &.{}, &.{});
        return inst;
    }
};

fn constValue(inst: *const Instance, e: module_mod.ConstExpr) u64 {
    return switch (e) {
        .value => |v| v.bits,
        .ref_null => 0,
        .ref_func => |f| inst.funcs[f].ref(),
        .global => |g| inst.globals[g].value,
    };
}
