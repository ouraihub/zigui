//! DXGI flip-model HWND swapchain. ABI from dxgi.h, dxgi1_2.h and d3d11.h in the
//! installed Zig Windows headers; the adapter-to-factory lookup follows nanoui's
//! `src/windows/d3d.zig`. All operations take place on the owning UI thread.
const std = @import("std");
const api = @import("d3d11_api.zig");
const HWND = @import("../system/win32.zig").HWND;
const Com = api.Com;
const Guid = api.Guid;
const HResult = api.HResult;
const Error = api.Error;

const iid_dxgi_device: Guid = .{
    .a = 0x54ec77fa,
    .b = 0x1377,
    .c = 0x44e6,
    .d = .{ 0x8c, 0x32, 0x88, 0xfd, 0x5f, 0x44, 0xc8, 0x4c },
};
const iid_factory2: Guid = .{
    .a = 0x50c83a1c,
    .b = 0xe072,
    .c = 0x4c48,
    .d = .{ 0x87, 0xb0, 0x36, 0x30, 0xfa, 0x36, 0xa6, 0xd0 },
};
const iid_texture2d: Guid = .{
    .a = 0x6f15aaf2,
    .b = 0xd208,
    .c = 0x4e89,
    .d = .{ 0x9a, 0xb4, 0x48, 0x95, 0x35, 0xd3, 0x4f, 0x9c },
};

const SwapDesc = extern struct {
    width: u32,
    height: u32,
    format: u32 = api.format_bgra8,
    stereo: i32 = 0,
    sample_count: u32 = 1,
    sample_quality: u32 = 0,
    usage: u32 = 0x20, // DXGI_USAGE_RENDER_TARGET_OUTPUT
    buffer_count: u32 = 2,
    scaling: u32 = 0, // DXGI_SCALING_STRETCH
    effect: u32 = 4, // DXGI_SWAP_EFFECT_FLIP_DISCARD
    alpha_mode: u32 = 3, // DXGI_ALPHA_MODE_IGNORE
    flags: u32 = 0,
};

/// Owns the swapchain and its cached render-target view, not the HWND or the device.
pub const SwapChain = struct {
    obj: *Com,
    width: u32,
    height: u32,
    rtv: ?*Com = null,

    /// `hwnd` and `dev` must outlive the chain. Sizes are nonzero physical pixels.
    pub fn init(dev: *Com, hwnd: HWND, width: u32, height: u32) Error!SwapChain {
        const Query = *const fn (*Com, *const Guid, *?*Com) callconv(.winapi) HResult;
        var dxgi_out: ?*Com = null;
        const query_hr = dev.slot(0, Query)(dev, &iid_dxgi_device, &dxgi_out);
        const dxgi = try api.created(query_hr, &dxgi_out);
        defer api.release(dxgi);
        const GetAdapter = *const fn (*Com, *?*Com) callconv(.winapi) HResult;
        var adapter_out: ?*Com = null;
        const adapter = try api.created(dxgi.slot(7, GetAdapter)(dxgi, &adapter_out), &adapter_out);
        defer api.release(adapter);
        var factory_out: ?*Com = null;
        const factory = try api.created(
            adapter.slot(6, Query)(adapter, &iid_factory2, &factory_out),
            &factory_out,
        );
        defer api.release(factory);
        const Create = *const fn (
            *Com,
            *Com,
            HWND,
            *const SwapDesc,
            ?*const anyopaque,
            ?*Com,
            *?*Com,
        ) callconv(.winapi) HResult;
        const desc: SwapDesc = .{ .width = width, .height = height };
        var swap_out: ?*Com = null;
        const swap = try api.created(
            factory.slot(15, Create)(factory, dev, hwnd, &desc, null, null, &swap_out),
            &swap_out,
        );
        errdefer api.release(swap);
        // Do not let Alt+Enter invoke DXGI's implicit exclusive fullscreen mode.
        const Associate = *const fn (*Com, HWND, u32) callconv(.winapi) HResult;
        try api.check(factory.slot(8, Associate)(factory, hwnd, 2)); // DXGI_MWA_NO_ALT_ENTER
        return .{ .obj = swap, .width = width, .height = height };
    }

    /// Releases the chain; `ctx` must belong to the same device.
    pub fn deinit(self: *SwapChain, ctx: *Com) void {
        api.release(self.rtv);
        api.release(self.obj);
        // Flush deferred destruction so the same HWND can immediately accept a new flip chain.
        api.flush(ctx);
        self.* = undefined;
    }

    /// Gets a borrowed backbuffer view, valid through the next resize or deinit.
    /// The caller must unbind it after drawing, before a resize can release it.
    pub fn target(self: *SwapChain, dev: *Com, width: u32, height: u32) Error!*Com {
        if (self.width != width or self.height != height) {
            api.release(self.rtv);
            self.rtv = null;
            const Resize = *const fn (*Com, u32, u32, u32, u32, u32) callconv(.winapi) HResult;
            // Zero buffer count/format preserves the original count and format.
            try api.check(self.obj.slot(13, Resize)(self.obj, 0, width, height, 0, 0));
            self.width = width;
            self.height = height;
        }
        if (self.rtv) |rtv| return rtv;
        const GetBuffer = *const fn (*Com, u32, *const Guid, *?*Com) callconv(.winapi) HResult;
        var out: ?*Com = null;
        const hr = self.obj.slot(9, GetBuffer)(self.obj, 0, &iid_texture2d, &out);
        const back = try api.created(hr, &out);
        defer api.release(back);
        const rtv = try api.renderView(dev, back);
        self.rtv = rtv;
        return rtv;
    }

    /// Owns an output reference independently of the swapchain, transferable to the ticker.
    pub fn output(self: *const SwapChain) ?Output {
        const GetOutput = *const fn (*Com, *?*Com) callconv(.winapi) HResult;
        var out: ?*Com = null;
        if (self.obj.slot(15, GetOutput)(self.obj, &out) < 0) return null;
        return .{ .obj = out orelse return null };
    }

    /// Queues a vsynced present. Occlusion is a success status, not a device failure.
    pub fn present(self: *SwapChain) Error!void {
        const Present = *const fn (*Com, u32, u32) callconv(.winapi) HResult;
        try api.check(self.obj.slot(8, Present)(self.obj, 1, 0));
    }
};

/// One owned IDXGIOutput reference. The ticker only waits on this output, never the device.
pub const Output = struct {
    obj: *Com,

    pub fn deinit(self: Output) void {
        api.release(self.obj);
    }

    pub fn wait(self: Output) bool {
        const Wait = *const fn (*Com) callconv(.winapi) HResult;
        return self.obj.slot(10, Wait)(self.obj) >= 0;
    }
};

comptime {
    std.debug.assert(@sizeOf(SwapDesc) == 48);
}
