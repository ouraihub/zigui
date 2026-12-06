//! Windows build-host tool; not linked into the renderer.
const std = @import("std");
const Module = *opaque {};
const Blob = extern struct {
    vtable: [*]const *const anyopaque,

    fn slot(self: *Blob, comptime index: usize, comptime F: type) F {
        return @ptrCast(@alignCast(self.vtable[index]));
    }

    fn bytes(self: *Blob) []const u8 {
        const ptr = self.slot(3, *const fn (*Blob) callconv(.winapi) [*]const u8)(self);
        const len = self.slot(4, *const fn (*Blob) callconv(.winapi) usize)(self);
        return ptr[0..len];
    }

    fn release(self: *Blob) void {
        _ = self.slot(2, *const fn (*Blob) callconv(.winapi) u32)(self);
    }
};
const Compile = *const fn ([*]const u8, usize, [*:0]const u8, ?*const anyopaque, ?*anyopaque, [*:0]const u8, [*:0]const u8, u32, u32, *?*Blob, *?*Blob) callconv(.winapi) i32;
extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?*anyopaque, u32) callconv(.winapi) ?Module;
extern "kernel32" fn GetProcAddress(Module, [*:0]const u8) callconv(.winapi) ?*const anyopaque;
extern "kernel32" fn FreeLibrary(Module) callconv(.winapi) i32;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 3) return error.InvalidArgument;
    const cwd = std.Io.Dir.cwd();
    const source = try cwd.readFileAlloc(init.io, args[1], a, .limited(1 << 20));
    const out = try cwd.createDirPathOpen(init.io, args[2], .{});
    defer out.close(init.io);

    const search_system32 = 0x800;
    const dll = LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("d3dcompiler_47.dll"), null, search_system32) orelse
        return error.ShaderCompilerUnavailable;
    defer _ = FreeLibrary(dll);
    const proc = GetProcAddress(dll, "D3DCompile") orelse return error.ShaderCompilerUnavailable;
    const compile: Compile = @ptrCast(@alignCast(proc));
    for ([_]struct { entry: [:0]const u8, profile: [:0]const u8, file: []const u8 }{
        .{ .entry = "vertex", .profile = "vs_5_0", .file = "vertex.dxbc" },
        .{ .entry = "pixel", .profile = "ps_5_0", .file = "pixel.dxbc" },
        .{ .entry = "pixelSubpixel", .profile = "ps_5_0", .file = "pixel_subpixel.dxbc" },
    }) |shader| {
        var code: ?*Blob = null;
        defer if (code) |blob| blob.release();
        var diagnostics: ?*Blob = null;
        defer if (diagnostics) |blob| blob.release();
        const ieee_strictness = 0x2000;
        const hr = compile(source.ptr, source.len, "d3d11.hlsl", null, null, shader.entry, shader.profile, ieee_strictness, 0, &code, &diagnostics);
        if (hr < 0 or code == null) {
            std.debug.print("{s} ({s}): D3DCompile status 0x{x}: {s}\n", .{
                shader.entry, shader.profile, @as(u32, @bitCast(hr)), if (diagnostics) |blob| blob.bytes() else "no diagnostics",
            });
            return error.ShaderCompileFailed;
        }
        try out.writeFile(init.io, .{ .sub_path = shader.file, .data = code.?.bytes() });
    }
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);
    try out.writeFile(init.io, .{ .sub_path = "source.sha256", .data = &hex });
}
