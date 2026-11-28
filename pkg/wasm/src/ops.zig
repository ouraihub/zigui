//! The compiled instruction format. Opcodes reuse WebAssembly's byte values where one exists;
//! `0xFC nn` becomes `0x100 + nn`; branch-free control flow is resolved at compile time.
const types = @import("types.zig");
const ValType = types.ValType;

/// `a` and `b` depend on `op`; see each constant.
pub const Inst = extern struct {
    op: u16,
    a: u32 = 0,
    b: u64 = 0,
};

/// A branch target: the instruction to continue at, how many slots to keep, and the slot
/// height above the frame base to move them to.
pub const Target = struct { pc: u32, keep: u32, height: u32 };

pub const @"unreachable": u16 = 0x00;
/// a: target pc; b: keep << 32 | height.
pub const br: u16 = 0x0c;
pub const br_if: u16 = 0x0d;
/// Branches when the popped condition is zero; compiled from `if`.
pub const br_unless: u16 = 0x1ff;
/// a: first `Target` in the function's table; b: target count, the last being the default.
pub const br_table: u16 = 0x0e;
/// a: result count.
pub const ret: u16 = 0x0f;
/// a: function index.
pub const call: u16 = 0x10;
/// a: type index; b: table index.
pub const call_indirect: u16 = 0x11;
pub const drop: u16 = 0x1a;
pub const select: u16 = 0x1b;
/// a: local index.
pub const local_get: u16 = 0x20;
pub const local_set: u16 = 0x21;
pub const local_tee: u16 = 0x22;
/// a: global index.
pub const global_get: u16 = 0x23;
pub const global_set: u16 = 0x24;
/// a: table index.
pub const table_get: u16 = 0x25;
pub const table_set: u16 = 0x26;
/// Loads `0x28...0x35` and stores `0x36...0x3e`; a: static offset.
pub const memory_size: u16 = 0x3f;
pub const memory_grow: u16 = 0x40;
/// b: the value's raw slot bits. Every constant, including `ref.null`, compiles to this.
pub const @"const": u16 = 0x42;
pub const ref_is_null: u16 = 0xd1;
/// a: function index.
pub const ref_func: u16 = 0xd2;
/// a: data index.
pub const memory_init: u16 = 0x108;
pub const data_drop: u16 = 0x109;
pub const memory_copy: u16 = 0x10a;
pub const memory_fill: u16 = 0x10b;
/// a: element index; b: table index.
pub const table_init: u16 = 0x10c;
pub const elem_drop: u16 = 0x10d;
/// a: destination table; b: source table.
pub const table_copy: u16 = 0x10e;
/// a: table index.
pub const table_grow: u16 = 0x10f;
pub const table_size: u16 = 0x110;
pub const table_fill: u16 = 0x111;

pub const Sig = struct { in: []const ValType, out: ValType };

const i = ValType.i32;
const l = ValType.i64;
const f = ValType.f32;
const d = ValType.f64;

/// The operand and result types of a numeric instruction, or null for any other opcode.
pub fn numeric(code: u16) ?Sig {
    return switch (code) {
        0x45 => .{ .in = &.{i}, .out = i },
        0x46...0x4f => .{ .in = &.{ i, i }, .out = i },
        0x50 => .{ .in = &.{l}, .out = i },
        0x51...0x5a => .{ .in = &.{ l, l }, .out = i },
        0x5b...0x60 => .{ .in = &.{ f, f }, .out = i },
        0x61...0x66 => .{ .in = &.{ d, d }, .out = i },
        0x67...0x69 => .{ .in = &.{i}, .out = i },
        0x6a...0x78 => .{ .in = &.{ i, i }, .out = i },
        0x79...0x7b => .{ .in = &.{l}, .out = l },
        0x7c...0x8a => .{ .in = &.{ l, l }, .out = l },
        0x8b...0x91 => .{ .in = &.{f}, .out = f },
        0x92...0x98 => .{ .in = &.{ f, f }, .out = f },
        0x99...0x9f => .{ .in = &.{d}, .out = d },
        0xa0...0xa6 => .{ .in = &.{ d, d }, .out = d },
        0xa7 => .{ .in = &.{l}, .out = i },
        0xa8, 0xa9 => .{ .in = &.{f}, .out = i },
        0xaa, 0xab => .{ .in = &.{d}, .out = i },
        0xac, 0xad => .{ .in = &.{i}, .out = l },
        0xae, 0xaf => .{ .in = &.{f}, .out = l },
        0xb0, 0xb1 => .{ .in = &.{d}, .out = l },
        0xb2, 0xb3 => .{ .in = &.{i}, .out = f },
        0xb4, 0xb5 => .{ .in = &.{l}, .out = f },
        0xb6 => .{ .in = &.{d}, .out = f },
        0xb7, 0xb8 => .{ .in = &.{i}, .out = d },
        0xb9, 0xba => .{ .in = &.{l}, .out = d },
        0xbb => .{ .in = &.{f}, .out = d },
        0xbc => .{ .in = &.{f}, .out = i },
        0xbd => .{ .in = &.{d}, .out = l },
        0xbe => .{ .in = &.{i}, .out = f },
        0xbf => .{ .in = &.{l}, .out = d },
        0xc0, 0xc1 => .{ .in = &.{i}, .out = i },
        0xc2...0xc4 => .{ .in = &.{l}, .out = l },
        0x100, 0x101 => .{ .in = &.{f}, .out = i },
        0x102, 0x103 => .{ .in = &.{d}, .out = i },
        0x104, 0x105 => .{ .in = &.{f}, .out = l },
        0x106, 0x107 => .{ .in = &.{d}, .out = l },
        else => null,
    };
}

/// A load or store: the value type, the bytes accessed, and whether it stores.
pub const Access = struct { type: ValType, bytes: u8, store: bool };

pub fn memoryAccess(code: u16) ?Access {
    return switch (code) {
        0x28 => .{ .type = i, .bytes = 4, .store = false },
        0x29 => .{ .type = l, .bytes = 8, .store = false },
        0x2a => .{ .type = f, .bytes = 4, .store = false },
        0x2b => .{ .type = d, .bytes = 8, .store = false },
        0x2c, 0x2d => .{ .type = i, .bytes = 1, .store = false },
        0x2e, 0x2f => .{ .type = i, .bytes = 2, .store = false },
        0x30, 0x31 => .{ .type = l, .bytes = 1, .store = false },
        0x32, 0x33 => .{ .type = l, .bytes = 2, .store = false },
        0x34, 0x35 => .{ .type = l, .bytes = 4, .store = false },
        0x36 => .{ .type = i, .bytes = 4, .store = true },
        0x37 => .{ .type = l, .bytes = 8, .store = true },
        0x38 => .{ .type = f, .bytes = 4, .store = true },
        0x39 => .{ .type = d, .bytes = 8, .store = true },
        0x3a => .{ .type = i, .bytes = 1, .store = true },
        0x3b => .{ .type = i, .bytes = 2, .store = true },
        0x3c => .{ .type = l, .bytes = 1, .store = true },
        0x3d => .{ .type = l, .bytes = 2, .store = true },
        0x3e => .{ .type = l, .bytes = 4, .store = true },
        else => null,
    };
}
