//! Validates and emits variable, reference, table, and memory instructions.
//! The caller owns the operand stack and instruction stream.
const std = @import("std");
const ops = @import("ops.zig");
const Reader = @import("reader.zig").Reader;
const module_mod = @import("module.zig");
const Error = module_mod.Error;

pub fn variable(c: anytype, r: *Reader, code: u16) Error!void {
    const m = c.m;
    switch (code) {
        0x20, 0x21, 0x22 => {
            const i = try local(c, r);
            const t = c.locals[i];
            if (code != 0x20) try c.expect(t);
            if (code != 0x21) try c.push(t);
            try c.emit(.{ .op = code, .a = i });
        },
        0x23, 0x24 => {
            const g = try r.uleb(u32);
            if (g >= m.globals.len) return error.Invalid;
            const t = m.globals[g];
            if (code == 0x24) {
                if (!t.mutable) return error.Invalid;
                try c.expect(t.val);
            } else try c.push(t.val);
            try c.emit(.{ .op = code, .a = g });
        },
        else => unreachable,
    }
}

pub fn reference(c: anytype, r: *Reader, code: u16) Error!void {
    const m = c.m;
    switch (code) {
        0xd0 => try c.constant(try module_mod.refType(r), 0),
        0xd1 => {
            const got = try c.pop();
            if (got != null and !got.?.isRef()) return error.Invalid;
            try c.push(.i32);
            try c.emit(.{ .op = ops.ref_is_null });
        },
        0xd2 => {
            const f = try r.uleb(u32);
            if (f >= m.funcs.len) return error.Invalid;
            if (f >= c.refs.bit_length or !c.refs.isSet(f)) return error.Invalid;
            try c.push(.funcref);
            try c.emit(.{ .op = ops.ref_func, .a = f });
        },
        else => unreachable,
    }
}

pub fn tableOp(c: anytype, r: *Reader, code: u16) Error!void {
    const m = c.m;
    switch (code) {
        0x25, 0x26 => {
            const t = try table(c, r);
            const elem_t = m.tables[t].elem;
            if (code == 0x26) try c.expect(elem_t);
            try c.expect(.i32);
            if (code == 0x25) try c.push(elem_t);
            try c.emit(.{ .op = code, .a = t });
        },
        ops.table_init => {
            const e = try elem(c, r);
            const t = try table(c, r);
            if (m.elems[e].type != m.tables[t].elem) return error.Invalid;
            try c.expectAll(&.{ .i32, .i32, .i32 });
            try c.emit(.{ .op = code, .a = e, .b = t });
        },
        ops.elem_drop => try c.emit(.{ .op = code, .a = try elem(c, r) }),
        ops.table_copy => {
            const dst = try table(c, r);
            const src = try table(c, r);
            if (m.tables[dst].elem != m.tables[src].elem) return error.Invalid;
            try c.expectAll(&.{ .i32, .i32, .i32 });
            try c.emit(.{ .op = code, .a = dst, .b = src });
        },
        ops.table_grow, ops.table_size, ops.table_fill => {
            const t = try table(c, r);
            const elem_t = m.tables[t].elem;
            switch (code) {
                ops.table_grow => try c.expectAll(&.{ elem_t, .i32 }),
                ops.table_fill => try c.expectAll(&.{ .i32, elem_t, .i32 }),
                else => {},
            }
            if (code != ops.table_fill) try c.push(.i32);
            try c.emit(.{ .op = code, .a = t });
        },
        else => unreachable,
    }
}

pub fn memory(c: anytype, r: *Reader, code: u16) Error!void {
    switch (code) {
        0x3f, 0x40 => {
            try memoryZero(c, r);
            if (code == 0x40) try c.expect(.i32);
            try c.push(.i32);
            try c.emit(.{ .op = code });
        },
        ops.memory_init => {
            const d = try data(c, r);
            try memoryZero(c, r);
            try c.expectAll(&.{ .i32, .i32, .i32 });
            try c.emit(.{ .op = code, .a = d });
        },
        ops.data_drop => try c.emit(.{ .op = code, .a = try data(c, r) }),
        ops.memory_copy => {
            try memoryZero(c, r);
            try memoryZero(c, r);
            try c.expectAll(&.{ .i32, .i32, .i32 });
            try c.emit(.{ .op = code });
        },
        ops.memory_fill => {
            try memoryZero(c, r);
            try c.expectAll(&.{ .i32, .i32, .i32 });
            try c.emit(.{ .op = code });
        },
        else => unreachable,
    }
}

pub fn memoryAccess(c: anytype, r: *Reader, code: u16, access: ops.Access) Error!void {
    // WebAssembly 3.0 memarg: bit 6 announces a memory index; offsets are read as u64.
    const flags = try r.uleb(u32);
    if (flags >= 0x80) return error.Malformed;
    if (flags & 0x40 != 0 and try r.uleb(u32) >= c.m.memories.len) return error.Invalid;
    const alignment = flags & 0x3f;
    const wide = try r.uleb(u64);
    if (c.m.memories.len == 0) return error.Invalid;
    if (wide > std.math.maxInt(u32)) return error.Invalid;
    const offset: u32 = @intCast(wide);
    if ((@as(u64, 1) << @intCast(alignment)) > access.bytes) return error.Invalid;
    if (access.store) {
        try c.expect(access.type);
        try c.expect(.i32);
    } else {
        try c.expect(.i32);
    }
    try c.emit(.{ .op = code, .a = offset });
    if (!access.store) try c.push(access.type);
}

fn local(c: anytype, r: *Reader) Error!u32 {
    const i = try r.uleb(u32);
    if (i >= c.locals.len) return error.Invalid;
    return i;
}

fn table(c: anytype, r: *Reader) Error!u32 {
    const i = try r.uleb(u32);
    if (i >= c.m.tables.len) return error.Invalid;
    return i;
}

fn memoryZero(c: anytype, r: *Reader) Error!void {
    if (try r.byte() != 0) return error.Malformed;
    if (c.m.memories.len == 0) return error.Invalid;
}

fn data(c: anytype, r: *Reader) Error!u32 {
    const i = try r.uleb(u32);
    if (i >= c.m.datas.len) return error.Invalid;
    if (!c.has_data_count) return error.Malformed;
    return i;
}

fn elem(c: anytype, r: *Reader) Error!u32 {
    const i = try r.uleb(u32);
    if (i >= c.m.elems.len) return error.Invalid;
    return i;
}
