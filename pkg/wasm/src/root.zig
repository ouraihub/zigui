//! A small WebAssembly 2.0 interpreter for Autocode extensions: core instructions without
//! vectors, one memory, host functions, and per-call fuel and memory limits. Pure Zig, no
//! libc. Design references: the WebAssembly 2.0 specification and wasmtime's fuel and
//! resource-limit semantics (Apache-2.0 WITH LLVM-exception); no wasmtime code is copied.
const types = @import("types.zig");
const module = @import("module.zig");
const store = @import("store.zig");

pub const ValType = types.ValType;
pub const FuncType = types.FuncType;
pub const Limits = types.Limits;
pub const Trap = types.Trap;
pub const page_size = types.page_size;
pub const Module = module.Module;
pub const ParseError = module.Error;
pub const parse = module.parse;

pub const Store = store.Store;
pub const StoreLimits = store.Limits;
pub const Instance = store.Instance;
pub const Func = store.Func;
pub const Caller = store.Caller;
pub const Extern = store.Extern;
pub const Resolver = store.Resolver;

test {
    _ = @import("reader.zig");
    _ = @import("numeric.zig");
}
