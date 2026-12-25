//! Windows D3D11 instance renderer. All methods (including destruction) run on the
//! creating UI thread. The immediate context and pipeline state are private to this renderer.
const std = @import("std");
const api = @import("d3d11_api.zig");
const SwapChain = @import("d3d11_dxgi.zig").SwapChain;
const HWND = @import("../system/win32.zig").HWND;
const Instance = @import("../../../render/instance.zig").Instance;
const Pixmap = @import("../../../render/png.zig").Pixmap;
const Atlas = @import("../../../text/system.zig").Atlas;
const Image = @import("../../../render/image.zig").Image;
const Com = api.Com;

/// `.auto` prefers hardware, then retries device creation with software WARP.
pub const Driver = enum { auto, hardware, warp };
pub const InitObserver = api.InitObserver;

const shader_dir = "d3d11_shaders/";
const vertex_code = @embedFile(shader_dir ++ "vertex.dxbc");
const pixel_code = @embedFile(shader_dir ++ "pixel.dxbc");
const subpixel_code = @embedFile(shader_dir ++ "pixel_subpixel.dxbc");

comptime {
    @setEvalBranchQuota(2_000_000);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(@embedFile("d3d11.hlsl"), &hash, .{});
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(hash, .lower), @embedFile(shader_dir ++ "source.sha256")))
        @compileError("Stale D3D11 bytecode: run `zig build regen-d3d11-shaders` on Windows");
}

/// `DeviceLost` means discard the renderer and recreate it. `D3DUnavailable` means no requested
/// feature-level 11 device could be opened. Shader and other D3D errors allow CPU fallback.
/// `InvalidSize` covers malformed or oversized surfaces; `TooManyInstances` bounds buffer size.
/// `NoSwapChain` means `present` was called on an offscreen-only renderer.
pub const Error = api.Error || error{ InvalidSize, TooManyInstances, NoSwapChain };

/// Owns COM references and GPU allocations. Internal fields; do not mutate or copy after init.
pub const Renderer = struct {
    device: api.Device,
    vs: *Com,
    ps: *Com,
    blend: *Com,
    ps_subpixel: *Com,
    blend_subpixel: *Com,
    frame: *Com,
    swap: ?SwapChain = null,
    offscreen: ?Offscreen = null,
    glyphs: ?GlyphTexture = null,
    image_texture: ?ImageTexture = null,
    buffer: ?InstanceBuffer = null,

    /// Opens a device and creates shaders from embedded bytecode; no HWND is required.
    pub fn init(driver: Driver) Error!Renderer {
        return initRenderer(driver, null);
    }

    fn initRenderer(driver: Driver, observer: ?InitObserver) Error!Renderer {
        var device = try api.Device.init(switch (driver) {
            .auto => null,
            .hardware => .hardware,
            .warp => .warp,
        }, observer);
        errdefer device.deinit();
        const dev = device.object;
        const vs = try InitObserver.measure(observer, .gpu_shader_create, api.createShader, .{ dev, vertex_code, true });
        errdefer api.release(vs);
        const ps = try InitObserver.measure(observer, .gpu_shader_create, api.createShader, .{ dev, pixel_code, false });
        errdefer api.release(ps);
        const blend = try InitObserver.measure(observer, .gpu_pipeline_state, api.premulBlend, .{dev});
        errdefer api.release(blend);
        const ps_subpixel = try InitObserver.measure(observer, .gpu_shader_create, api.createShader, .{ dev, subpixel_code, false });
        errdefer api.release(ps_subpixel);
        const blend_subpixel = try InitObserver.measure(observer, .gpu_pipeline_state, api.subpixelBlend, .{dev});
        errdefer api.release(blend_subpixel);
        const frame_desc: api.BufferDesc = .{ .bytes = 16, .bind = 0x4 }; // CONSTANT_BUFFER
        const frame = try InitObserver.measure(observer, .gpu_pipeline_state, api.buffer, .{ dev, &frame_desc });
        return .{
            .device = device,
            .vs = vs,
            .ps = ps,
            .blend = blend,
            .ps_subpixel = ps_subpixel,
            .blend_subpixel = blend_subpixel,
            .frame = frame,
        };
    }

    /// As `init`, plus a vsynced flip-discard swapchain. The HWND must outlive this renderer.
    /// Sizes are physical client pixels; a minimized window may pass zero here or to `present`.
    pub fn initForWindow(driver: Driver, hwnd: HWND, width: u32, height: u32, observer: ?InitObserver) Error!Renderer {
        const w = @max(1, width);
        const h = @max(1, height);
        try validateSize(w, h);
        var self = try initRenderer(driver, observer);
        errdefer self.deinit();
        self.swap = try InitObserver.measure(observer, .gpu_swapchain, SwapChain.init, .{ self.device.object, hwnd, w, h });
        return self;
    }

    /// Returns the native driver actually selected; never `.auto`.
    pub fn activeDriver(self: *const Renderer) Driver {
        return switch (self.device.driver) {
            .hardware => .hardware,
            .warp => .warp,
        };
    }

    /// Releases GPU resources and invalidates `self`, without destroying the HWND.
    pub fn deinit(self: *Renderer) void {
        if (self.swap) |*swap| swap.deinit(self.device.context);
        if (self.offscreen) |*offscreen| offscreen.deinit();
        if (self.glyphs) |*glyphs| glyphs.deinit();
        if (self.image_texture) |*tex| tex.deinit();
        if (self.buffer) |*buffer| buffer.deinit();
        api.release(self.frame);
        api.release(self.blend_subpixel);
        api.release(self.ps_subpixel);
        api.release(self.blend);
        api.release(self.ps);
        api.release(self.vs);
        self.device.deinit();
        self.* = undefined;
    }

    /// Acquires the current display output for an animation tick, if there is one.
    pub fn output(self: *const Renderer) ?@import("d3d11_dxgi.zig").Output {
        return if (self.swap) |*swap| swap.output() else null;
    }

    /// Clears, draws in slice order, then vsync-presents. Resizes on nonzero client-size changes.
    /// A zero-sized frame is skipped. `clear` is premultiplied sRGB RGBA. The atlas and instances
    /// are borrowed for the call only; use `Atlas.markDirty` after writing coverage.
    pub fn present(
        self: *Renderer,
        width: u32,
        height: u32,
        atlas: *const Atlas,
        instances: []const Instance,
        images: []const Image,
        clear: [4]f32,
    ) Error!void {
        const swap = if (self.swap) |*chain| chain else return error.NoSwapChain;
        if (width == 0 or height == 0) return;
        try validateSize(width, height);
        const view = try swap.target(self.device.object, width, height);
        try self.draw(view, width, height, atlas, instances, images, clear);
        try swap.present();
    }

    /// Clears and draws into a cached offscreen texture, then blocks for a staging readback.
    /// The caller supplies a nonempty `out` Pixmap; result rows are tightly packed BGRA8.
    /// `clear` is premultiplied sRGB RGBA. Inputs are borrowed for this call only;
    /// Use `Atlas.markDirty` after writing coverage.
    pub fn renderOffscreen(
        self: *Renderer,
        out: *Pixmap,
        atlas: *const Atlas,
        instances: []const Instance,
        images: []const Image,
        clear: [4]f32,
    ) Error!void {
        try validateSize(out.w, out.h);
        if (out.data.len != @as(usize, out.w) * out.h) return error.InvalidSize;
        if (self.offscreen == null or !self.offscreen.?.matches(out.w, out.h)) {
            const next = try Offscreen.init(self.device.object, out.w, out.h);
            if (self.offscreen) |*old| old.deinit();
            self.offscreen = next;
        }
        const surface = &self.offscreen.?;
        try self.draw(surface.rtv, out.w, out.h, atlas, instances, images, clear);
        const ctx = self.device.context;
        api.copy(ctx, surface.staging, surface.color);
        const mapped = try api.mapRead(ctx, surface.staging);
        defer api.unmap(ctx, surface.staging);
        const row_bytes = @as(usize, out.w) * @sizeOf(u32);
        const pitch: usize = mapped.row_pitch;
        const bytes = std.mem.sliceAsBytes(out.data);
        for (0..out.h) |y| {
            @memcpy(bytes[y * row_bytes ..][0..row_bytes], mapped.data[y * pitch ..][0..row_bytes]);
        }
    }

    fn draw(
        self: *Renderer,
        view: *Com,
        width: u32,
        height: u32,
        atlas: *const Atlas,
        instances: []const Instance,
        images: []const Image,
        clear: [4]f32,
    ) Error!void {
        const ctx = self.device.context;
        const size: [2]f32 = .{ @floatFromInt(width), @floatFromInt(height) };
        if (instances.len != 0) {
            try self.uploadInstances(instances);
            try self.uploadAtlas(atlas);
        }
        api.beginDraw(
            ctx,
            view,
            size,
            &clear,
            if (self.buffer) |b| b.srv else null,
            if (self.glyphs) |g| g.srv else null,
            self.frame,
            self.vs,
            self.ps,
            self.blend,
        );
        defer api.endDraw(ctx);
        var first: usize = 0;
        var subpixel = false;
        const opaque_target = clear[3] == 1;
        while (first < instances.len) {
            var end = first + 1;
            const instance = instances[first];
            const use_subpixel = opaque_target and instance.kind == .glyph_subpixel;
            if (use_subpixel != subpixel) {
                api.setPixelPipeline(
                    ctx,
                    if (use_subpixel) self.ps_subpixel else self.ps,
                    if (use_subpixel) self.blend_subpixel else self.blend,
                );
                subpixel = use_subpixel;
            }
            const image_view = if (instance.kind == .image) blk: {
                const index = instance.extra[0];
                if (!(index >= 0 and index < @as(f32, @floatFromInt(images.len)))) {
                    return error.InvalidSize;
                }
                break :blk try self.uploadImage(images[@intFromFloat(index)]);
            } else blk: {
                while (end < instances.len and instances[end].kind != .image and
                    (opaque_target and instances[end].kind == .glyph_subpixel) == use_subpixel) : (end += 1)
                {}
                break :blk null;
            };
            const constants = extern struct { size: [2]f32, first: u32, pad: u32 };
            api.update(ctx, self.frame, null, &constants{
                .size = size,
                .first = @intCast(first),
                .pad = 0,
            }, 0);
            api.drawRange(ctx, image_view, @intCast(end - first));
            first = end;
        }
        try self.device.checkAlive();
    }

    fn uploadImage(self: *Renderer, img: Image) Error!*Com {
        if (!img.valid()) return error.InvalidSize;
        const pitch = img.w * @sizeOf(u32);
        // ponytail: one scratch texture. Cache immutable assets when repeated uploads matter.
        if (self.image_texture) |*tex| {
            if (tex.w == img.w and tex.h == img.h) {
                api.update(self.device.context, tex.obj, null, img.pixels.ptr, pitch);
                return tex.srv;
            }
        }
        const obj = try api.texture(self.device.object, &.{
            .width = img.w,
            .height = img.h,
            .bind = api.bind_shader_resource,
        }, &.{ .data = img.pixels.ptr, .row_pitch = pitch, .slice_pitch = 0 });
        errdefer api.release(obj);
        const srv = try api.shaderView(self.device.object, obj, null);
        if (self.image_texture) |*tex| tex.deinit();
        self.image_texture = .{ .obj = obj, .srv = srv, .w = img.w, .h = img.h };
        return srv;
    }

    fn uploadInstances(self: *Renderer, instances: []const Instance) Error!void {
        // Stay within the 128 MiB minimum guaranteed FL11 resource size.
        const max = (128 * 1024 * 1024) / @sizeOf(Instance);
        if (instances.len > max) return error.TooManyInstances;
        if (self.buffer == null or self.buffer.?.capacity < instances.len) {
            const capacity = std.math.ceilPowerOfTwoAssert(u32, @intCast(@max(128, instances.len)));
            const next = try InstanceBuffer.init(self.device.object, capacity);
            if (self.buffer) |*old| old.deinit();
            self.buffer = next;
        }
        // CPU-access flags cannot be combined with BUFFER_STRUCTURED. UpdateSubresource on a
        // DEFAULT structured buffer keeps the shared ABI, with only the live range copied.
        const box: api.Box = .{
            .left = 0,
            .top = 0,
            .front = 0,
            .right = @intCast(instances.len * @sizeOf(Instance)),
            .bottom = 1,
            .back = 1,
        };
        api.update(self.device.context, self.buffer.?.obj, &box, instances.ptr, 0);
    }

    fn uploadAtlas(self: *Renderer, atlas: *const Atlas) Error!void {
        if (atlas.data.len != @as(usize, atlas.w) * atlas.h) return error.InvalidSize;
        if (atlas.w == 0 or atlas.h == 0) {
            if (self.glyphs) |*glyphs| glyphs.deinit();
            self.glyphs = null;
            return;
        }
        try validateSize(atlas.w, atlas.h);
        if (self.glyphs) |*glyphs| {
            if (glyphs.w == atlas.w and glyphs.h == atlas.h) {
                const same = glyphs.source == atlas.data.ptr and glyphs.owner == atlas;
                if (same and glyphs.generation == atlas.generation) return;
                const ctx = self.device.context;
                const dirty = if (same) atlas.dirtySince(glyphs.generation) else null;
                if (dirty) |r| {
                    const box: api.Box = .{
                        .left = r.x,
                        .top = r.y,
                        .front = 0,
                        .right = @as(u32, r.x) + r.w,
                        .bottom = @as(u32, r.y) + r.h,
                        .back = 1,
                    };
                    const start = @as(usize, r.y) * atlas.w + r.x;
                    api.update(ctx, glyphs.obj, &box, atlas.data[start..].ptr, atlas.w);
                } else {
                    api.update(ctx, glyphs.obj, null, atlas.data.ptr, atlas.w);
                }
                glyphs.generation = atlas.generation;
                glyphs.source = atlas.data.ptr;
                glyphs.owner = atlas;
                return;
            }
        }
        const next = try GlyphTexture.init(self.device.object, atlas);
        if (self.glyphs) |*old| old.deinit();
        self.glyphs = next;
    }
};

fn validateSize(width: u32, height: u32) Error!void {
    if (width == 0 or height == 0 or width > api.texture_limit or height > api.texture_limit) {
        return error.InvalidSize;
    }
}

const InstanceBuffer = struct {
    obj: *Com,
    srv: *Com,
    capacity: u32,

    fn init(dev: *Com, capacity: u32) Error!InstanceBuffer {
        const obj = try api.buffer(dev, &.{
            .bytes = capacity * @sizeOf(Instance),
            .bind = api.bind_shader_resource,
            .misc = 0x40, // D3D11_RESOURCE_MISC_BUFFER_STRUCTURED
            .stride = @sizeOf(Instance),
        });
        errdefer api.release(obj);
        return .{ .obj = obj, .srv = try api.shaderView(dev, obj, capacity), .capacity = capacity };
    }

    fn deinit(self: *InstanceBuffer) void {
        api.release(self.srv);
        api.release(self.obj);
        self.* = undefined;
    }
};

const GlyphTexture = struct {
    obj: *Com,
    srv: *Com,
    w: u16,
    h: u16,
    generation: u64,
    // Identities only, never dereferenced after upload.
    source: [*]const u8,
    owner: *const Atlas,

    fn init(dev: *Com, atlas: *const Atlas) Error!GlyphTexture {
        const obj = try api.texture(dev, &.{
            .width = atlas.w,
            .height = atlas.h,
            .format = api.format_r8,
            .bind = api.bind_shader_resource,
        }, &.{ .data = atlas.data.ptr, .row_pitch = atlas.w, .slice_pitch = 0 });
        errdefer api.release(obj);
        return .{
            .obj = obj,
            .srv = try api.shaderView(dev, obj, null),
            .w = atlas.w,
            .h = atlas.h,
            .generation = atlas.generation,
            .source = atlas.data.ptr,
            .owner = atlas,
        };
    }

    fn deinit(self: *GlyphTexture) void {
        api.release(self.srv);
        api.release(self.obj);
        self.* = undefined;
    }
};

const ImageTexture = struct {
    obj: *Com,
    srv: *Com,
    w: u32,
    h: u32,

    fn deinit(self: *ImageTexture) void {
        api.release(self.srv);
        api.release(self.obj);
        self.* = undefined;
    }
};

const Offscreen = struct {
    color: *Com,
    rtv: *Com,
    staging: *Com,
    w: u32,
    h: u32,

    fn init(dev: *Com, w: u32, h: u32) Error!Offscreen {
        const color = try api.texture(dev, &.{
            .width = w,
            .height = h,
            .bind = api.bind_render_target,
        }, null);
        errdefer api.release(color);
        const view = try api.renderView(dev, color);
        errdefer api.release(view);
        const staging = try api.texture(dev, &.{
            .width = w,
            .height = h,
            .usage = 3, // STAGING
            .cpu_access = 0x20000, // READ
        }, null);
        return .{ .color = color, .rtv = view, .staging = staging, .w = w, .h = h };
    }

    fn matches(self: *const Offscreen, w: u32, h: u32) bool {
        return self.w == w and self.h == h;
    }

    fn deinit(self: *Offscreen) void {
        api.release(self.staging);
        api.release(self.rtv);
        api.release(self.color);
        self.* = undefined;
    }
};

comptime {
    std.debug.assert(@sizeOf(Instance) == 128);
    std.debug.assert(@offsetOf(Instance, "kind") == 116);
    std.debug.assert(@offsetOf(Instance, "clip") == 64);
    std.debug.assert(@offsetOf(Instance, "extra") == 96);
    std.debug.assert(@offsetOf(Instance, "clip_radius") == 120);
}
