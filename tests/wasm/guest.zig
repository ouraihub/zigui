//! Freestanding consumer fixture; no WASI imports or ambient permissions.
extern "autocode" fn double(value: u32) u32;

export fn answer(value: u32) u32 {
    return double(value) +% 2;
}

export fn spin() noreturn {
    while (true) {
        asm volatile ("");
    }
}

export fn fail() noreturn {
    @trap();
}

export fn grow(pages: u32) i32 {
    return @intCast(@wasmMemoryGrow(0, pages));
}
