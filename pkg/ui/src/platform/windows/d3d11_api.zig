//! Windows-only D3D11/FXC ABI. Layouts and vtable slots follow d3d11.h, d3dcommon.h and
//! d3dcompiler.h from the installed Zig Windows headers. Native calls are synchronous on the
//! owning UI thread; object results carry one COM reference unless explicitly borrowed.
const std = @import("std");

pub const HResult = i32;
pub const Guid = extern struct { a: u32, b: u16, c: u16, d: [8]u8 };
const Module = *opaque {};

pub const Error = error{
    D3DUnavailable,
    ShaderCompilerUnavailable,
    ShaderCompileFailed,
    D3DCallFailed,
    DeviceLost,
};

/// Optional UI-thread timings for a single startup attempt. Repeated phases are additive.
pub const InitObserver = struct {
    pub const Phase = enum {
        gpu_runtime_load,
        gpu_device_create,
        gpu_compiler_load,
        gpu_shader_compile,
        gpu_shader_create,
        gpu_pipeline_state,
        gpu_compiler_unload,
        gpu_swapchain,
    };
    pub const Event = struct { phase: Phase, edge: enum { begin, end } };

    ptr: *anyopaque,
    notify: *const fn (*anyopaque, Event) void,

    pub inline fn measure(observer: ?InitObserver, phase: Phase, comptime func: anytype, args: anytype) @typeInfo(@TypeOf(func)).@"fn".return_type.? {
        if (observer) |o| o.notify(o.ptr, .{ .phase = phase, .edge = .begin });
        defer if (observer) |o| o.notify(o.ptr, .{ .phase = phase, .edge = .end });
        return @call(.auto, func, args);
    }
};

pub fn check(hr: HResult) Error!void {
    if (hr >= 0) return;
    return switch (@as(u32, @bitCast(hr))) {
        // DEVICE_REMOVED, DEVICE_HUNG, DEVICE_RESET, DRIVER_INTERNAL_ERROR.
        0x887a0005...0x887a0007, 0x887a0020 => error.DeviceLost,
        else => error.D3DCallFailed,
    };
}

pub fn created(hr: HResult, out: *const ?*Com) Error!*Com {
    try check(hr);
    return out.* orelse error.D3DCallFailed;
}

pub const Com = extern struct {
    vtable: [*]const *const anyopaque,

    pub fn slot(self: *Com, comptime index: usize, comptime F: type) F {
        return @ptrCast(@alignCast(self.vtable[index]));
    }
};

pub fn release(obj: ?*Com) void {
    if (obj) |p| _ = p.slot(2, *const fn (*Com) callconv(.winapi) u32)(p);
}

extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?*anyopaque, u32) callconv(.winapi) ?Module;
extern "kernel32" fn GetProcAddress(Module, [*:0]const u8) callconv(.winapi) ?*const anyopaque;
extern "kernel32" fn FreeLibrary(Module) callconv(.winapi) i32;

fn loadSystem(comptime name: []const u8) ?Module {
    const search_system32 = 0x800;
    return LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral(name), null, search_system32);
}

const CreateDevice = *const fn (
    ?*Com,
    u32,
    ?Module,
    u32,
    [*]const u32,
    u32,
    u32,
    *?*Com,
    ?*u32,
    *?*Com,
) callconv(.winapi) HResult;

/// Native D3D11 driver selectors; the renderer additionally supports hardware-first fallback.
pub const Driver = enum(u32) { hardware = 1, warp = 5 };

pub const Device = struct {
    module: Module,
    object: *Com,
    context: *Com,
    driver: Driver,

    /// Null tries hardware and then WARP; both require feature level 11.0 or higher.
    pub fn init(driver: ?Driver, observer: ?InitObserver) Error!Device {
        const dll = InitObserver.measure(observer, .gpu_runtime_load, loadSystem, .{"d3d11.dll"}) orelse return error.D3DUnavailable;
        errdefer _ = FreeLibrary(dll);
        const proc = GetProcAddress(dll, "D3D11CreateDevice") orelse return error.D3DUnavailable;
        const create: CreateDevice = @ptrCast(@alignCast(proc));
        if (driver) |kind| return InitObserver.measure(observer, .gpu_device_create, createOn, .{ dll, create, kind });
        return InitObserver.measure(observer, .gpu_device_create, createOn, .{ dll, create, Driver.hardware }) catch
            InitObserver.measure(observer, .gpu_device_create, createOn, .{ dll, create, Driver.warp });
    }

    fn createOn(dll: Module, create: CreateDevice, driver: Driver) Error!Device {
        const bgra_support = 0x20;
        const feature_level_11_0 = 0xb000;
        const sdk_version = 7;
        var device: ?*Com = null;
        errdefer release(device);
        var context: ?*Com = null;
        errdefer release(context);
        const hr = create(
            null,
            @backingInt(driver),
            null,
            bgra_support,
            &.{feature_level_11_0},
            1,
            sdk_version,
            &device,
            null,
            &context,
        );
        if (hr < 0) return error.D3DUnavailable;
        return .{
            .module = dll,
            .object = device orelse return error.D3DUnavailable,
            .context = context orelse return error.D3DUnavailable,
            .driver = driver,
        };
    }

    /// Consumes the device. The caller must release its other objects on the device first.
    pub fn deinit(self: *Device) void {
        self.context.slot(110, *const fn (*Com) callconv(.winapi) void)(self.context); // ClearState
        flush(self.context);
        release(self.context);
        release(self.object);
        _ = FreeLibrary(self.module);
        self.* = undefined;
    }

    /// Detects removal after a void/queued native operation, not GPU completion.
    pub fn checkAlive(self: *const Device) Error!void {
        const F = *const fn (*Com) callconv(.winapi) HResult;
        if (self.object.slot(39, F)(self.object) < 0) return error.DeviceLost;
    }
};

const Compile = *const fn (
    [*]const u8,
    usize,
    [*:0]const u8,
    ?*const anyopaque,
    ?*anyopaque,
    [*:0]const u8,
    [*:0]const u8,
    u32,
    u32,
    *?*Com,
    *?*Com,
) callconv(.winapi) HResult;

/// Only shader creation needs the compiler DLL; no returned object belongs to FXC.
pub const Compiler = struct {
    module: Module,
    compile: Compile,

    pub fn init() Error!Compiler {
        const dll = loadSystem("d3dcompiler_47.dll") orelse return error.ShaderCompilerUnavailable;
        errdefer _ = FreeLibrary(dll);
        const proc = GetProcAddress(dll, "D3DCompile") orelse
            return error.ShaderCompilerUnavailable;
        return .{ .module = dll, .compile = @ptrCast(@alignCast(proc)) };
    }

    pub fn deinit(self: *Compiler) void {
        _ = FreeLibrary(self.module);
        self.* = undefined;
    }

    pub fn shader(
        self: *const Compiler,
        dev: *Com,
        source: []const u8,
        entry: [*:0]const u8,
        profile: [*:0]const u8,
        comptime vertex: bool,
        observer: ?InitObserver,
    ) Error!*Com {
        const ieee_strictness = 0x2000;
        var code: ?*Com = null;
        defer release(code);
        var messages: ?*Com = null;
        defer release(messages);
        const hr = InitObserver.measure(observer, .gpu_shader_compile, callCompile, .{
            self.compile, source, entry, profile, ieee_strictness, &code, &messages,
        });
        if (hr < 0) return error.ShaderCompileFailed;
        const blob = code orelse return error.ShaderCompileFailed;
        const bytes = blob.slot(3, *const fn (*Com) callconv(.winapi) [*]const u8)(blob);
        const len = blob.slot(4, *const fn (*Com) callconv(.winapi) usize)(blob);
        const F = *const fn (*Com, [*]const u8, usize, ?*Com, *?*Com) callconv(.winapi) HResult;
        var out: ?*Com = null;
        const create = dev.slot(if (vertex) 12 else 15, F);
        return created(InitObserver.measure(observer, .gpu_shader_create, callCreateShader, .{ create, dev, bytes, len, &out }), &out);
    }

    fn callCompile(compile: Compile, source: []const u8, entry: [*:0]const u8, profile: [*:0]const u8, flags: u32, code: *?*Com, messages: *?*Com) HResult {
        return compile(source.ptr, source.len, "d3d11.hlsl", null, null, entry, profile, flags, 0, code, messages);
    }

    fn callCreateShader(create: *const fn (*Com, [*]const u8, usize, ?*Com, *?*Com) callconv(.winapi) HResult, dev: *Com, bytes: [*]const u8, len: usize, out: *?*Com) HResult {
        return create(dev, bytes, len, null, out);
    }
};

pub const format_bgra8 = 87;
pub const format_r8 = 61;
pub const texture_limit = 16384;

pub const TextureDesc = extern struct {
    width: u32,
    height: u32,
    mips: u32 = 1,
    array_size: u32 = 1,
    format: u32 = format_bgra8,
    sample_count: u32 = 1,
    sample_quality: u32 = 0,
    usage: u32 = 0,
    bind: u32 = 0,
    cpu_access: u32 = 0,
    misc: u32 = 0,
};

pub const Subresource = extern struct { data: *const anyopaque, row_pitch: u32, slice_pitch: u32 };
pub const bind_shader_resource = 0x8;
pub const bind_render_target = 0x20;

pub fn texture(dev: *Com, desc: *const TextureDesc, initial: ?*const Subresource) Error!*Com {
    const F = *const fn (
        *Com,
        *const TextureDesc,
        ?*const Subresource,
        *?*Com,
    ) callconv(.winapi) HResult;
    var out: ?*Com = null;
    return created(dev.slot(5, F)(dev, desc, initial, &out), &out);
}

pub const BufferDesc = extern struct {
    bytes: u32,
    usage: u32 = 0,
    bind: u32,
    cpu_access: u32 = 0,
    misc: u32 = 0,
    stride: u32 = 0,
};

pub fn buffer(dev: *Com, desc: *const BufferDesc) Error!*Com {
    const F = *const fn (
        *Com,
        *const BufferDesc,
        ?*const Subresource,
        *?*Com,
    ) callconv(.winapi) HResult;
    var out: ?*Com = null;
    return created(dev.slot(3, F)(dev, desc, null, &out), &out);
}

const SrvDesc = extern struct {
    // D3D11_SHADER_RESOURCE_VIEW_DESC, D3D11_SRV_DIMENSION_BUFFER, DXGI_FORMAT_UNKNOWN.
    format: u32 = 0,
    dimension: u32 = 1,
    first: u32 = 0,
    count: u32,
    union_padding: [2]u32 = @splat(0),
};

pub fn shaderView(dev: *Com, resource: *Com, buffer_count: ?u32) Error!*Com {
    const F = *const fn (*Com, *Com, ?*const SrvDesc, *?*Com) callconv(.winapi) HResult;
    var out: ?*Com = null;
    const desc: SrvDesc = .{ .count = buffer_count orelse 0 };
    const hr = dev.slot(7, F)(dev, resource, if (buffer_count != null) &desc else null, &out);
    return created(hr, &out);
}

pub fn renderView(dev: *Com, resource: *Com) Error!*Com {
    const F = *const fn (*Com, *Com, ?*const anyopaque, *?*Com) callconv(.winapi) HResult;
    var out: ?*Com = null;
    return created(dev.slot(9, F)(dev, resource, null, &out), &out);
}

const TargetBlend = extern struct {
    enable: i32 = 1,
    src: u32 = 2, // ONE
    dst: u32 = 6, // INV_SRC_ALPHA
    op: u32 = 1, // ADD
    src_alpha: u32 = 2,
    dst_alpha: u32 = 6,
    op_alpha: u32 = 1,
    mask: u8 = 0xf,
};
const BlendDesc = extern struct { alpha_to_coverage: i32, independent: i32, rt: [8]TargetBlend };

/// Single render target with independent source coverage for each RGB channel.
pub fn subpixelBlend(dev: *Com) Error!*Com {
    return createBlend(dev, .{ .dst = 17, .mask = 0x7 }); // INV_SRC1_COLOR; keep alpha
}

pub fn premulBlend(dev: *Com) Error!*Com {
    return createBlend(dev, .{});
}

fn createBlend(dev: *Com, target: TargetBlend) Error!*Com {
    const F = *const fn (*Com, *const BlendDesc, *?*Com) callconv(.winapi) HResult;
    var desc: BlendDesc = .{ .alpha_to_coverage = 0, .independent = 0, .rt = @splat(.{}) };
    desc.rt[0] = target;
    var out: ?*Com = null;
    return created(dev.slot(20, F)(dev, &desc, &out), &out);
}

pub const Box = extern struct {
    left: u32,
    top: u32,
    front: u32,
    right: u32,
    bottom: u32,
    back: u32,
};

/// The immediate context copies the borrowed source before returning.
pub fn update(ctx: *Com, dst: *Com, box: ?*const Box, src: *const anyopaque, pitch: u32) void {
    const F = *const fn (
        *Com,
        *Com,
        u32,
        ?*const Box,
        *const anyopaque,
        u32,
        u32,
    ) callconv(.winapi) void;
    ctx.slot(48, F)(ctx, dst, 0, box, src, pitch, 0);
}

pub fn copy(ctx: *Com, dst: *Com, src: *Com) void {
    ctx.slot(47, *const fn (*Com, *Com, *Com) callconv(.winapi) void)(ctx, dst, src);
}

pub const Mapping = extern struct { data: [*]const u8, row_pitch: u32, depth_pitch: u32 };

/// Blocks for pending staging copies; `data` is borrowed until `unmap`.
pub fn mapRead(ctx: *Com, resource: *Com) Error!Mapping {
    const F = *const fn (*Com, *Com, u32, u32, u32, *Mapping) callconv(.winapi) HResult;
    var mapped: Mapping = undefined;
    try check(ctx.slot(14, F)(ctx, resource, 0, 1, 0, &mapped)); // D3D11_MAP_READ
    return mapped;
}

pub fn unmap(ctx: *Com, resource: *Com) void {
    ctx.slot(15, *const fn (*Com, *Com, u32) callconv(.winapi) void)(ctx, resource, 0);
}

pub fn flush(ctx: *Com) void {
    ctx.slot(111, *const fn (*Com) callconv(.winapi) void)(ctx);
}

fn bindTarget(ctx: *Com, view: ?*Com) void {
    const F = *const fn (*Com, u32, ?[*]const ?*Com, ?*Com) callconv(.winapi) void;
    if (view) |rtv| ctx.slot(33, F)(ctx, 1, &.{rtv}, null) else ctx.slot(33, F)(ctx, 0, null, null);
}

const Viewport = extern struct { x: f32, y: f32, w: f32, h: f32, z0: f32, z1: f32 };

pub fn beginDraw(
    ctx: *Com,
    view: *Com,
    size: [2]f32,
    clear: *const [4]f32,
    instances: ?*Com,
    atlas: ?*Com,
    constants: *Com,
    vs: *Com,
    ps: *Com,
    blend: *Com,
) void {
    bindTarget(ctx, view);
    const Clear = *const fn (*Com, *Com, *const [4]f32) callconv(.winapi) void;
    ctx.slot(50, Clear)(ctx, view, clear);

    const vp: Viewport = .{ .x = 0, .y = 0, .w = size[0], .h = size[1], .z0 = 0, .z1 = 1 };
    const SetViewport = *const fn (*Com, u32, *const Viewport) callconv(.winapi) void;
    ctx.slot(44, SetViewport)(ctx, 1, &vp);
    const SetViews = *const fn (*Com, u32, u32, [*]const ?*Com) callconv(.winapi) void;
    ctx.slot(7, SetViews)(ctx, 0, 1, &.{constants}); // VSSetConstantBuffers
    ctx.slot(16, SetViews)(ctx, 0, 1, &.{constants}); // PSSetConstantBuffers
    ctx.slot(25, SetViews)(ctx, 0, 1, &.{instances}); // VSSetShaderResources
    ctx.slot(8, SetViews)(ctx, 0, 2, &.{ instances, atlas }); // PSSetShaderResources
    const SetShader = *const fn (*Com, *Com, ?[*]const ?*Com, u32) callconv(.winapi) void;
    ctx.slot(11, SetShader)(ctx, vs, null, 0);
    setPixelPipeline(ctx, ps, blend);
    ctx.slot(24, *const fn (*Com, u32) callconv(.winapi) void)(ctx, 5); // TRIANGLESTRIP
}

pub fn setPixelPipeline(ctx: *Com, ps: *Com, blend: *Com) void {
    const SetShader = *const fn (*Com, *Com, ?[*]const ?*Com, u32) callconv(.winapi) void;
    ctx.slot(9, SetShader)(ctx, ps, null, 0);
    const SetBlend = *const fn (*Com, *Com, ?*const [4]f32, u32) callconv(.winapi) void;
    ctx.slot(35, SetBlend)(ctx, blend, null, 0xffffffff);
}

pub fn drawRange(ctx: *Com, image: ?*Com, count: u32) void {
    const SetViews = *const fn (*Com, u32, u32, [*]const ?*Com) callconv(.winapi) void;
    if (image) |srv| ctx.slot(8, SetViews)(ctx, 2, 1, &.{srv});
    defer if (image != null) ctx.slot(8, SetViews)(ctx, 2, 1, &.{null});
    const DrawInstanced = *const fn (*Com, u32, u32, u32, u32) callconv(.winapi) void;
    ctx.slot(21, DrawInstanced)(ctx, 4, count, 0, 0);
}

pub fn endDraw(ctx: *Com) void {
    const SetViews = *const fn (*Com, u32, u32, [*]const ?*Com) callconv(.winapi) void;
    ctx.slot(25, SetViews)(ctx, 0, 1, &.{null});
    ctx.slot(8, SetViews)(ctx, 0, 2, &.{ null, null });
    bindTarget(ctx, null);
}

comptime {
    std.debug.assert(@sizeOf(TextureDesc) == 44);
    std.debug.assert(@sizeOf(BufferDesc) == 24);
    std.debug.assert(@sizeOf(SrvDesc) == 24);
    std.debug.assert(@sizeOf(TargetBlend) == 32);
    std.debug.assert(@sizeOf(BlendDesc) == 264);
}
