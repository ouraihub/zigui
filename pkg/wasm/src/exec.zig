//! The interpreter (spec §4.4). One loop runs every WebAssembly frame of a call; frames and
//! operands live in the store's preallocated stacks, so execution never allocates.
const std = @import("std");
const types = @import("types.zig");
const ops = @import("ops.zig");
const numeric = @import("numeric.zig");
const store_mod = @import("store.zig");
const Code = @import("compile.zig").Code;
const Store = store_mod.Store;
const Func = store_mod.Func;
const Instance = store_mod.Instance;
const Trap = types.Trap;

pub const Frame = struct {
    code: *const Code,
    instance: *Instance,
    pc: u32,
    /// Slot of the first local; operands start after the locals.
    base: u32,
};

/// Runs `f` with `args`, writing `results`. On a trap the store's stacks return to where they
/// were, so the store stays usable.
pub fn call(s: *Store, f: *const Func, args: []const u64, results: []u64) Trap!void {
    std.debug.assert(args.len == f.type.params.len and results.len == f.type.results.len);
    const saved_sp = s.sp;
    const saved_depth = s.depth;
    errdefer {
        s.sp = saved_sp;
        s.depth = saved_depth;
    }
    switch (f.impl) {
        .host => |h| return h.call(h.ctx, .{ .store = s, .instance = null }, args, results),
        .wasm => {},
    }
    if (args.len > s.stack.len - s.sp) return error.StackExhausted;
    @memcpy(s.stack[s.sp..][0..args.len], args);
    s.sp += @intCast(args.len);
    try enter(s, f);
    try run(s, saved_depth);
    @memcpy(results, s.stack[saved_sp..][0..results.len]);
    s.sp = saved_sp;
}

/// Pushes a frame for a WebAssembly function whose arguments are on top of the stack.
fn enter(s: *Store, f: *const Func) Trap!void {
    const w = f.impl.wasm;
    const code = w.code;
    if (s.depth == s.frames.len) return error.StackExhausted;
    const base = s.sp - code.params;
    const top = @as(u64, base) + code.locals.len + code.max_height;
    if (top > s.stack.len) return error.StackExhausted;
    @memset(s.stack[s.sp .. base + code.locals.len], 0);
    s.sp = base + @as(u32, @intCast(code.locals.len));
    s.frames[s.depth] = .{ .code = code, .instance = w.instance, .pc = 0, .base = base };
    s.depth += 1;
}

/// Calls a host function from WebAssembly; its arguments are on top of the stack.
fn callHost(s: *Store, f: *const Func, caller: *Instance) Trap!void {
    const h = f.impl.host;
    const np: u32 = @intCast(f.type.params.len);
    const nr: u32 = @intCast(f.type.results.len);
    const at = s.sp - np;
    if (@as(u64, s.sp) + nr > s.stack.len) return error.StackExhausted;
    const args = s.stack[at..s.sp];
    const results = s.stack[s.sp..][0..nr];
    try h.call(h.ctx, .{ .store = s, .instance = caller }, args, results);
    std.mem.copyForwards(u64, s.stack[at..][0..nr], results);
    s.sp = at + nr;
}

inline fn moveTo(st: []u64, sp: u32, dst: u32, keep: u32) u32 {
    if (dst != sp - keep) std.mem.copyForwards(u64, st[dst..][0..keep], st[sp - keep .. sp]);
    return dst + keep;
}

fn run(s: *Store, stop: u32) Trap!void {
    const st = s.stack;
    var fuel: u64 = s.fuel orelse std.math.maxInt(u64);
    defer if (s.fuel != null) {
        s.fuel = fuel;
    };
    var fr = &s.frames[s.depth - 1];
    var insts = fr.code.insts;
    var inst = fr.instance;
    var operands: u32 = fr.base + @as(u32, @intCast(fr.code.locals.len));
    var pc: u32 = 0;
    var sp: u32 = s.sp;
    errdefer s.sp = sp;
    while (true) {
        if (fuel == 0) return error.OutOfFuel;
        fuel -= 1;
        const in = insts[pc];
        pc += 1;
        switch (in.op) {
            ops.@"unreachable" => return error.Unreachable,
            ops.br => {
                pc = in.a;
                sp = moveTo(st, sp, operands + @as(u32, @truncate(in.b)), @intCast(in.b >> 32));
            },
            ops.br_if => {
                sp -= 1;
                if (@as(u32, @truncate(st[sp])) != 0) {
                    pc = in.a;
                    sp = moveTo(st, sp, operands + @as(u32, @truncate(in.b)), @intCast(in.b >> 32));
                }
            },
            ops.br_unless => {
                sp -= 1;
                if (@as(u32, @truncate(st[sp])) == 0) pc = in.a;
            },
            ops.br_table => {
                sp -= 1;
                const n: u32 = @intCast(in.b);
                const k = @min(@as(u32, @truncate(st[sp])), n - 1);
                const t = fr.code.targets[in.a + k];
                pc = t.pc;
                sp = moveTo(st, sp, operands + t.height, t.keep);
            },
            ops.ret => {
                sp = moveTo(st, sp, fr.base, in.a);
                s.depth -= 1;
                if (s.depth == stop) {
                    s.sp = sp;
                    return;
                }
                fr = &s.frames[s.depth - 1];
                insts = fr.code.insts;
                inst = fr.instance;
                operands = fr.base + @as(u32, @intCast(fr.code.locals.len));
                pc = fr.pc;
            },
            ops.call, ops.call_indirect => {
                const callee: *const Func = if (in.op == ops.call) inst.funcs[in.a] else blk: {
                    sp -= 1;
                    const i = @as(u32, @truncate(st[sp]));
                    const table = inst.tables[@intCast(in.b)];
                    if (i >= table.elems.len) return error.UndefinedElement;
                    if (table.elems[i] == 0) return error.UninitializedElement;
                    const f = Func.fromRef(table.elems[i]);
                    if (!f.type.eql(inst.module.types[in.a])) return error.IndirectCallTypeMismatch;
                    break :blk f;
                };
                fr.pc = pc;
                s.sp = sp;
                switch (callee.impl) {
                    .host => {
                        s.fuel = if (s.fuel != null) fuel else null;
                        try callHost(s, callee, inst);
                        if (s.fuel) |left| fuel = left;
                        sp = s.sp;
                    },
                    .wasm => {
                        try enter(s, callee);
                        fr = &s.frames[s.depth - 1];
                        insts = fr.code.insts;
                        inst = fr.instance;
                        operands = fr.base + @as(u32, @intCast(fr.code.locals.len));
                        pc = 0;
                        sp = s.sp;
                    },
                }
            },
            ops.drop => sp -= 1,
            ops.select => {
                sp -= 2;
                if (@as(u32, @truncate(st[sp + 1])) == 0) st[sp - 1] = st[sp];
            },
            ops.local_get => {
                st[sp] = st[fr.base + in.a];
                sp += 1;
            },
            ops.local_set => {
                sp -= 1;
                st[fr.base + in.a] = st[sp];
            },
            ops.local_tee => st[fr.base + in.a] = st[sp - 1],
            ops.global_get => {
                st[sp] = inst.globals[in.a].value;
                sp += 1;
            },
            ops.global_set => {
                sp -= 1;
                inst.globals[in.a].value = st[sp];
            },
            ops.@"const" => {
                st[sp] = in.b;
                sp += 1;
            },
            ops.ref_is_null => st[sp - 1] = @intFromBool(st[sp - 1] == 0),
            ops.ref_func => {
                st[sp] = inst.funcs[in.a].ref();
                sp += 1;
            },
            0x28...0x3e => sp = try memoryAccess(inst.memory.?, in, st, sp),
            ops.memory_size => {
                st[sp] = inst.memory.?.pages();
                sp += 1;
            },
            ops.memory_grow => {
                const delta: u32 = @truncate(st[sp - 1]);
                st[sp - 1] = s.growMemory(inst.memory.?, delta) orelse 0xffff_ffff;
            },
            0x45...0xc4, 0x100...0x107 => sp = @intCast(try numeric.run(in.op, st, sp)),
            else => {
                s.sp = sp;
                try bulk(s, inst, in, st);
                sp = s.sp;
            },
        }
    }
}

fn memoryAccess(m: *store_mod.Memory, in: ops.Inst, st: []u64, sp: u32) Trap!u32 {
    const access = ops.memoryAccess(in.op).?;
    const at: u32 = if (access.store) sp - 2 else sp - 1;
    const addr = @as(u64, @as(u32, @truncate(st[at]))) + in.a;
    const bytes = m.slice(addr, access.bytes) orelse return error.MemoryOutOfBounds;
    if (access.store) {
        const v = st[sp - 1];
        switch (access.bytes) {
            1 => bytes[0] = @truncate(v),
            2 => std.mem.writeInt(u16, bytes[0..2], @truncate(v), .little),
            4 => std.mem.writeInt(u32, bytes[0..4], @truncate(v), .little),
            else => std.mem.writeInt(u64, bytes[0..8], v, .little),
        }
        return sp - 2;
    }
    st[at] = switch (in.op) {
        0x28, 0x2a, 0x35 => std.mem.readInt(u32, bytes[0..4], .little),
        0x29, 0x2b => std.mem.readInt(u64, bytes[0..8], .little),
        0x2c => @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(bytes[0]))))),
        0x2d, 0x31 => bytes[0],
        0x2e => @as(u32, @bitCast(@as(i32, std.mem.readInt(i16, bytes[0..2], .little)))),
        0x2f, 0x33 => std.mem.readInt(u16, bytes[0..2], .little),
        0x30 => @bitCast(@as(i64, @as(i8, @bitCast(bytes[0])))),
        0x32 => @bitCast(@as(i64, std.mem.readInt(i16, bytes[0..2], .little))),
        else => @bitCast(@as(i64, std.mem.readInt(i32, bytes[0..4], .little))), // 0x34
    };
    return sp;
}

/// Table access and bulk memory/table instructions (spec §4.4.6–4.4.7).
fn bulk(s: *Store, inst: *Instance, in: ops.Inst, st: []u64) Trap!void {
    var sp = s.sp;
    defer s.sp = sp;
    switch (in.op) {
        ops.data_drop => inst.datas[in.a] = &.{},
        ops.elem_drop => inst.elems[in.a] = &.{},
        ops.table_get => {
            const t = inst.tables[in.a];
            const i: u32 = @truncate(st[sp - 1]);
            if (i >= t.elems.len) return error.TableOutOfBounds;
            st[sp - 1] = t.elems[i];
        },
        ops.table_set => {
            sp -= 2;
            const t = inst.tables[in.a];
            const i: u32 = @truncate(st[sp]);
            if (i >= t.elems.len) return error.TableOutOfBounds;
            t.elems[i] = st[sp + 1];
        },
        ops.table_size => {
            st[sp] = inst.tables[in.a].elems.len;
            sp += 1;
        },
        ops.table_grow => {
            sp -= 1;
            const delta: u32 = @truncate(st[sp]);
            st[sp - 1] = s.growTable(inst.tables[in.a], delta, st[sp - 1]) orelse 0xffff_ffff;
        },
        else => {
            sp -= 3;
            const a: u32 = @truncate(st[sp]);
            const b = st[sp + 1];
            const n: u32 = @truncate(st[sp + 2]);
            switch (in.op) {
                ops.memory_init => try memoryInit(inst, in.a, a, @truncate(b), n),
                ops.memory_copy => {
                    const m = inst.memory.?;
                    const dst = m.slice(a, n) orelse return error.MemoryOutOfBounds;
                    const src = m.slice(@as(u32, @truncate(b)), n) orelse
                        return error.MemoryOutOfBounds;
                    if (@intFromPtr(dst.ptr) < @intFromPtr(src.ptr)) {
                        std.mem.copyForwards(u8, dst, src);
                    } else std.mem.copyBackwards(u8, dst, src);
                },
                ops.memory_fill => {
                    const dst = inst.memory.?.slice(a, n) orelse return error.MemoryOutOfBounds;
                    @memset(dst, @truncate(b));
                },
                ops.table_init => try tableInit(inst, @intCast(in.b), in.a, a, @truncate(b), n),
                ops.table_copy => {
                    const dst = inst.tables[in.a];
                    const src = inst.tables[@intCast(in.b)];
                    const from: u32 = @truncate(b);
                    if (@as(u64, a) + n > dst.elems.len or @as(u64, from) + n > src.elems.len)
                        return error.TableOutOfBounds;
                    if (a < from) {
                        std.mem.copyForwards(u64, dst.elems[a..][0..n], src.elems[from..][0..n]);
                    } else std.mem.copyBackwards(u64, dst.elems[a..][0..n], src.elems[from..][0..n]);
                },
                ops.table_fill => {
                    const t = inst.tables[in.a];
                    if (@as(u64, a) + n > t.elems.len) return error.TableOutOfBounds;
                    @memset(t.elems[a..][0..n], b);
                },
                else => unreachable, // the compiler emits no other opcode here
            }
        },
    }
}

/// `memory.init` (spec §4.4.7.11), also used for active data segments.
pub fn memoryInit(inst: *Instance, data: u32, dst: u32, src: u32, n: u32) Trap!void {
    const seg = inst.datas[data];
    const to = inst.memory.?.slice(dst, n) orelse return error.MemoryOutOfBounds;
    if (@as(u64, src) + n > seg.len) return error.MemoryOutOfBounds;
    @memcpy(to, seg[src..][0..n]);
}

/// `table.init` (spec §4.4.6.9), also used for active element segments.
pub fn tableInit(inst: *Instance, table: u32, elem: u32, dst: u32, src: u32, n: u32) Trap!void {
    const seg = inst.elems[elem];
    const t = inst.tables[table];
    if (@as(u64, dst) + n > t.elems.len or @as(u64, src) + n > seg.len)
        return error.TableOutOfBounds;
    @memcpy(t.elems[dst..][0..n], seg[src..][0..n]);
}
