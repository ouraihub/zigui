//! Win32 window presentation, device recovery, and GDI fallback.
const base = @import("zigui_base");
const w = @import("../system/win32.zig");
const d3d = @import("../render/d3d11.zig");
const Window = @import("window.zig").Window;
const Pixmap = @import("../../../render/png.zig").Pixmap;
const raster = @import("../../../render/raster.zig");
const Allocator = @import("std").mem.Allocator;

/// Starts the window's swapchain when GPU rendering is requested and available.
pub fn openGpu(self: *Window, observer: ?d3d.InitObserver) bool {
    const driver = self.gpu_driver orelse return false;
    var rc: w.RECT = undefined;
    if (w.GetClientRect(self.hwnd, &rc) == 0) return false;
    const pw: u32 = @intCast(@max(0, rc.right - rc.left));
    const ph: u32 = @intCast(@max(0, rc.bottom - rc.top));
    self.gpu = d3d.Renderer.initForWindow(driver, self.hwnd, pw, ph, observer) catch |err| {
        self.log.warn("ui.window.gpu_unavailable", .{
            .code = base.Code.unavailable,
            .device_lost = err == error.DeviceLost,
        });
        return false;
    };
    self.log.info("ui.window.gpu_ready", .{ .driver = self.gpu.?.activeDriver() });
    if (self.pixmap) |*pm| pm.deinit(self.gpa);
    self.pixmap = null;
    return true;
}

/// Releases the swapchain; the window can keep rendering on the CPU.
pub fn dropGpu(self: *Window) void {
    if (self.gpu) |*gpu| gpu.deinit();
    self.gpu = null;
}

fn renderGpu(self: *Window) bool {
    var rc: w.RECT = undefined;
    if (w.GetClientRect(self.hwnd, &rc) == 0) return false;
    const pw: u32 = @intCast(@max(0, rc.right - rc.left));
    const ph: u32 = @intCast(@max(0, rc.bottom - rc.top));
    if (pw == 0 or ph == 0) return false;
    const c = &self.ctx;
    const clear = c.theme.background.premul();
    var retried = false;
    while (self.gpu) |*gpu| {
        gpu.present(pw, ph, c.text.atlas(), c.instances.items, c.images.items, clear) catch |err| {
            dropGpu(self);
            if (err == error.DeviceLost and !retried) {
                retried = true;
                if (openGpu(self, null)) continue;
            }
            self.log.warn("ui.window.gpu_fallback", .{
                .code = base.Code.unavailable,
                .device_lost = err == error.DeviceLost,
            });
            renderCpu(self);
            return false;
        };
        return true;
    }
    return false;
}

/// Renders the current frame into the window's CPU pixmap.
pub fn renderCpu(self: *Window) void {
    renderPixmap(self) catch {
        self.log.err("ui.window.render_failed", .{ .code = base.Code.out_of_memory });
    };
}

fn renderPixmap(self: *Window) Allocator.Error!void {
    var rc: w.RECT = undefined;
    if (w.GetClientRect(self.hwnd, &rc) == 0) return;
    const pw: u32 = @intCast(@max(1, rc.right - rc.left));
    const ph: u32 = @intCast(@max(1, rc.bottom - rc.top));
    if (self.pixmap) |p| if (p.w != pw or p.h != ph) {
        self.pixmap.?.deinit(self.gpa);
        self.pixmap = null;
    };
    if (self.pixmap == null) self.pixmap = try Pixmap.init(self.gpa, pw, ph);
    const pm = &self.pixmap.?;
    pm.fill(raster.blend(0, self.ctx.theme.background.premul(), 1));
    raster.draw(.{
        .pixmap = pm,
        .atlas = self.ctx.text.atlas(),
        .images = self.ctx.images.items,
        .opaque_target = self.ctx.theme.background.a == 1,
    }, self.ctx.instances.items);
}

/// Handles WM_PAINT using the swapchain or the CPU pixmap.
pub fn present(self: *Window) ?Window.Presentation {
    var ps: w.PAINTSTRUCT = undefined;
    const dc = w.BeginPaint(self.hwnd, &ps) orelse return null;
    defer _ = w.EndPaint(self.hwnd, &ps);
    if (self.gpu != null and renderGpu(self)) return switch (self.gpu.?.activeDriver()) {
        .hardware => .hardware,
        .warp => .warp,
        .auto => unreachable, // `activeDriver` returns the selected driver, not the request.
    };
    if (self.pixmap) |*pm| if (@import("../render/gdi_present.zig").blit(dc, pm)) return .gdi;
    return null;
}
