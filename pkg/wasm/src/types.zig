//! WebAssembly 2.0 core types (spec §2.3), without vector types. Values travel as raw 64-bit
//! slots: integers zero-extended, floats as their bit patterns, references as an address
//! plus one with zero meaning null.
const std = @import("std");

pub const ValType = enum(u8) {
    i32 = 0x7f,
    i64 = 0x7e,
    f32 = 0x7d,
    f64 = 0x7c,
    funcref = 0x70,
    externref = 0x6f,

    pub fn isRef(t: ValType) bool {
        return t == .funcref or t == .externref;
    }
};

pub const FuncType = struct {
    params: []const ValType,
    results: []const ValType,

    pub fn eql(a: FuncType, b: FuncType) bool {
        return std.mem.eql(ValType, a.params, b.params) and
            std.mem.eql(ValType, a.results, b.results);
    }
};

/// Sizes in pages or elements. `max` is null when unbounded.
pub const Limits = struct {
    min: u32,
    max: ?u32 = null,

    /// Import matching (spec §4.5.2.2): `self` provides at least what `want` requires.
    pub fn matches(self: Limits, want: Limits) bool {
        if (self.min < want.min) return false;
        const want_max = want.max orelse return true;
        const max = self.max orelse return false;
        return max <= want_max;
    }
};

pub const TableType = struct { elem: ValType, limits: Limits };
pub const MemoryType = struct { limits: Limits };
pub const GlobalType = struct { val: ValType, mutable: bool };

pub const ExternKind = enum(u8) { func = 0, table = 1, memory = 2, global = 3 };

/// The bytes of one 64 KiB page.
pub const page_size = 64 * 1024;
/// The largest memory a 32-bit address can reach.
pub const max_pages = 65536;

/// Execution stopped; the instance's state up to that point is kept.
pub const Trap = error{
    Unreachable,
    MemoryOutOfBounds,
    TableOutOfBounds,
    UndefinedElement,
    UninitializedElement,
    IndirectCallTypeMismatch,
    IntegerOverflow,
    IntegerDivideByZero,
    InvalidConversion,
    StackExhausted,
    OutOfFuel,
    /// A host function refused the call.
    HostFailure,
};
