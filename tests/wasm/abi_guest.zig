//! Deliberate ABI contract failures, one per freestanding build.
const kind = @import("fixture_options").kind;
var buffer: [4096]u8 = undefined;

export fn autocode_abi_version() u32 {
    return if (kind == .version) 2 else 1;
}

export fn autocode_buffer() u32 {
    return if (kind == .offset) @wasmMemorySize(0) * 65536 else @intFromPtr(&buffer);
}

const Result = if (kind == .signature) i64 else i32;

export fn autocode_call(_: u32) Result {
    if (kind == .oversized) return buffer.len + 1;
    const output = if (kind == .json) "{" else "{\"path\":\"not-a-candidate\"}";
    @memcpy(buffer[0..output.len], output);
    return output.len;
}
