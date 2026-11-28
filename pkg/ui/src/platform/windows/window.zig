//! A Win32 window that runs a view: Per-Monitor V2 DPI, input translated to points, frames
//! rendered by D3D11, with CPU rasterization and GDI when the GPU backend is unavailable.
//! Frames run only on input, resize, DPI change or `wake`; an idle window waits in
//! GetMessage and uses no CPU.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("zigui_base");
const w = @import("win32.zig");
const translate = @import("translate.zig");
const frameless = @import("frameless.zig");
const window_class = @import("window_class.zig");
const Ime = @import("ime.zig").Ime;
const ime_api = @import("ime_api.zig");
const Ticker = @import("ticker.zig").Ticker;
const SystemClipboard = @import("clipboard.zig").SystemClipboard;
const intent = @import("../../intent.zig");
const context = @import("../../context.zig");
const text_mod = @import("../../text.zig");
const types = @import("../../types.zig");
const input = @import("../../input.zig");
const raster = @import("../../raster.zig");
const Pixmap = @import("../../png.zig").Pixmap;
const Theme = @import("../../theme.zig").Theme;
const d3d = @import("d3d11.zig");
const uia = @import("uia.zig");

pub const Options = struct {
    title: [:0]const u8 = "zigui",
    /// Logical points; scaled by the monitor's DPI.
    size: types.Size = .{ .w = 640, .h = 400 },
    /// Hidden windows still get messages and draw; tests use them.
    visible: bool = true,
    theme: Theme = .light,
    log: base.Logger = .disabled,
    /// No system title bar: the view draws its own (`ui.titleBar`) and declares where it
    /// drags; the system still snaps, maximizes and resizes from the edges.
    frameless: bool = false,
    /// Needed for animation frames; null leaves `ctx.animate` without effect.
    io: ?std.Io = null,
    /// Null selects CPU/GDI; `.auto` tries hardware and then WARP.
    gpu: ?d3d.Driver = .auto,
    /// UI-thread callbacks run outside view construction, with host-owned context.
    frame_hooks: ?FrameHooks = null,
};

pub const FrameHooks = struct {
    ptr: *anyopaque,
    before: *const fn (*anyopaque) void,
    after: *const fn (*anyopaque) void,
    settings_changed: ?*const fn (*anyopaque) void = null,
};

pub const Error = error{ WindowCreateFailed, OutOfMemory };

const wm_wake = w.WM_APP + 1;

pub const Window = struct {
    gpa: Allocator,
    log: base.Logger,
    hwnd: w.HWND,
    ctx: context.Context,
    view: context.View,
    translator: translate.Translator = .{},
    ime: Ime = .{},
    pixmap: ?Pixmap = null,
    gpu: ?d3d.Renderer = null,
    gpu_driver: ?d3d.Driver,
    /// Set by `wake` on any thread, cleared by the UI thread before the frame it asked for:
    /// many wakes before that frame post one message.
    wake_pending: std.atomic.Value(bool) = .init(false),
    tracking_leave: bool = false,
    frames: u64 = 0,
    closed: bool = false,
    /// The window procedure handles messages only once `init` has filled in this struct.
    ready: bool = false,
    frameless: bool,
    clip: SystemClipboard,
    ticker: ?Ticker = null,
    cursors: [5]?w.HCURSOR = @splat(null),
    automation: ?*uia.Bridge = null,
    building: bool = false,
    picking_path: bool = false,
    frame_hooks: ?FrameHooks,

    /// Creates the window. `self` must stay at this address until `deinit` (the window
    /// procedure finds it through the HWND).
    pub fn init(
        self: *Window,
        gpa: Allocator,
        text: text_mod.TextSystem,
        view: context.View,
        opts: Options,
    ) Error!void {
        // Fails harmlessly when already set (by a manifest or an earlier window).
        _ = w.SetProcessDpiAwarenessContext(w.per_monitor_aware_v2);
        const inst = w.GetModuleHandleW(null);
        try window_class.register(inst, wndProc);
        self.* = .{
            .gpa = gpa,
            .log = opts.log,
            .hwnd = undefined,
            .ctx = context.Context.init(gpa, text, opts.size),
            .view = view,
            .frameless = opts.frameless,
            .clip = .{ .gpa = gpa, .owner = null },
            .gpu_driver = opts.gpu,
            .frame_hooks = opts.frame_hooks,
        };
        for (&self.cursors, 0..) |*cur, i| {
            cur.* = w.LoadCursorW(null, cursorId(@fromBackingInt(@intCast(i))));
        }
        self.ctx.theme = opts.theme;
        self.ctx.log = opts.log;
        errdefer self.ctx.deinit();
        var title_buf: [256]u16 = undefined;
        const title = window_class.utf16z(&title_buf, opts.title);
        const hwnd = w.CreateWindowExW(
            0,
            window_class.name,
            title,
            w.WS_OVERLAPPEDWINDOW,
            w.CW_USEDEFAULT,
            w.CW_USEDEFAULT,
            100,
            100,
            null,
            null,
            inst,
            self,
        ) orelse {
            self.log.err("ui.window.create_failed", .{ .win32_error = w.GetLastError() });
            return error.WindowCreateFailed;
        };
        self.hwnd = hwnd;
        self.ready = true;
        self.clip.owner = hwnd;
        self.ctx.clipboard = self.clip.clipboard();
        self.applyDpi(w.GetDpiForWindow(hwnd));
        // Size the client area to the requested points at this monitor's DPI.
        const dpi = w.GetDpiForWindow(hwnd);
        var r: w.RECT = .{
            .left = 0,
            .top = 0,
            .right = @intFromFloat(@round(opts.size.w * self.ctx.scale)),
            .bottom = @intFromFloat(@round(opts.size.h * self.ctx.scale)),
        };
        if (!opts.frameless) {
            _ = w.AdjustWindowRectExForDpi(&r, w.WS_OVERLAPPEDWINDOW, 0, 0, dpi);
        }
        // SWP_NOMOVE; SWP_FRAMECHANGED makes a frameless window recompute its client area.
        const flags = w.SWP_NOZORDER | w.SWP_NOACTIVATE | 0x0002 | 0x0020;
        _ = w.SetWindowPos(hwnd, null, 0, 0, r.right - r.left, r.bottom - r.top, flags);
        if (self.gpu_driver != null) _ = self.openGpu();
        if (opts.io) |io| {
            self.ticker = @as(Ticker, undefined);
            self.ticker.?.start(io, self.waker()) catch {
                self.ticker = null;
                self.log.warn("ui.window.ticker_failed", .{});
            };
        }
        if (opts.visible) _ = w.ShowWindow(hwnd, w.SW_SHOW);
        self.log.info("ui.window.created", .{ .dpi = dpi, .frameless = opts.frameless });
    }

    /// Destroys the window on its creating thread.
    pub fn deinit(self: *Window) void {
        if (!self.closed) _ = w.DestroyWindow(self.hwnd);
        if (self.pixmap) |*p| p.deinit(self.gpa);
        self.ctx.deinit();
        self.ime.deinit(self.gpa);
        self.* = undefined;
    }

    /// Requests a frame from any thread. Stop callers before destroying the window.
    pub fn waker(self: *Window) base.Waker {
        return .{ .ptr = self, .wakeFn = wakeFn };
    }

    fn wakeFn(p: *anyopaque) void {
        const self: *Window = @ptrCast(@alignCast(p));
        if (self.wake_pending.swap(true, .acq_rel)) return;
        if (w.PostMessageW(self.hwnd, wm_wake, 0, 0) == 0) self.wake_pending.store(false, .release);
    }

    /// Handles messages until the window closes.
    pub fn run(self: *Window) void {
        var msg: w.MSG = undefined;
        while (!self.closed and w.GetMessageW(&msg, null, 0, 0) > 0) {
            self.ime.dispatch(self.hwnd, &msg);
        }
    }

    /// Handles the messages already queued, without waiting; for tests.
    pub fn pump(self: *Window) void {
        var msg: w.MSG = undefined;
        while (!self.closed and w.PeekMessageW(&msg, null, 0, 0, w.PM_REMOVE) != 0) {
            self.ime.dispatch(self.hwnd, &msg);
        }
    }

    /// Shows the system path chooser; caller owns the result, null means cancel.
    /// Blocks until it closes. Call between frames, not while building.
    pub fn pickPath(
        self: *Window,
        gpa: Allocator,
        title: []const u8,
        kind: @import("file_dialog.zig").Kind,
    ) @import("file_dialog.zig").Error!?[]u8 {
        std.debug.assert(!self.building);
        if (self.picking_path) return error.DialogFailed;
        self.picking_path = true;
        defer self.picking_path = false;
        _ = w.ReleaseCapture();
        return @import("file_dialog.zig").pick(gpa, self.hwnd, title, kind);
    }

    /// Runs a frame now and repaints the window.
    pub fn frame(self: *Window) void {
        if (self.closed or self.building) return;
        self.wake_pending.store(false, .release);
        self.building = true;
        if (self.frame_hooks) |hooks| hooks.before(hooks.ptr);
        self.ctx.runFrame(self.view);
        self.building = false;
        if (self.closed) return;
        self.frames += 1;
        self.ime.afterFrame(self.hwnd, &self.ctx);
        if (self.gpu == null) self.renderCpu();
        _ = w.InvalidateRect(self.hwnd, null, 0);
        if (self.ctx.animating) if (self.ticker) |*t| {
            const output = if (self.gpu) |*gpu| gpu.output() else null;
            t.request(output);
        };
        if (self.ctx.action) |a| self.act(a);
        if (self.automation) |bridge| bridge.afterFrame(self.ctx.focus);
        if (!self.closed and !self.picking_path) if (self.frame_hooks) |hooks| hooks.after(hooks.ptr);
    }

    fn act(self: *Window, a: intent.Action) void {
        switch (a) {
            .minimize => _ = w.ShowWindow(self.hwnd, w.SW_MINIMIZE),
            .toggle_maximize => _ = w.ShowWindow(
                self.hwnd,
                if (w.IsZoomed(self.hwnd) != 0) w.SW_RESTORE else w.SW_MAXIMIZE,
            ),
            .close => _ = w.PostMessageW(self.hwnd, w.WM_CLOSE, 0, 0),
        }
    }

    fn openGpu(self: *Window) bool {
        const driver = self.gpu_driver orelse return false;
        var rc: w.RECT = undefined;
        if (w.GetClientRect(self.hwnd, &rc) == 0) return false;
        const pw: u32 = @intCast(@max(0, rc.right - rc.left));
        const ph: u32 = @intCast(@max(0, rc.bottom - rc.top));
        self.gpu = d3d.Renderer.initForWindow(driver, self.hwnd, pw, ph) catch |err| {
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

    fn dropGpu(self: *Window) void {
        if (self.gpu) |*gpu| gpu.deinit();
        self.gpu = null;
    }

    fn renderGpu(self: *Window) bool {
        var rc: w.RECT = undefined;
        if (w.GetClientRect(self.hwnd, &rc) == 0) return false;
        const pw: u32 = @intCast(@max(0, rc.right - rc.left));
        const ph: u32 = @intCast(@max(0, rc.bottom - rc.top));
        const c = &self.ctx;
        const clear = c.theme.background.premul();
        var retried = false;
        while (self.gpu) |*gpu| {
            gpu.present(pw, ph, c.text.atlas(), c.instances.items, c.images.items, clear) catch |err| {
                self.dropGpu();
                if (err == error.DeviceLost and !retried) {
                    retried = true;
                    if (self.openGpu()) continue;
                }
                self.log.warn("ui.window.gpu_fallback", .{
                    .code = base.Code.unavailable,
                    .device_lost = err == error.DeviceLost,
                });
                self.renderCpu();
                return false;
            };
            return true;
        }
        return false;
    }

    fn renderCpu(self: *Window) void {
        self.renderPixmap() catch {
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
        }, self.ctx.instances.items);
    }

    fn applyDpi(self: *Window, dpi: u32) void {
        const s: f32 = @as(f32, @floatFromInt(dpi)) / 96;
        self.ctx.scale = s;
        self.translator.scale = s;
    }

    fn resized(self: *Window) void {
        var rc: w.RECT = undefined;
        _ = w.GetClientRect(self.hwnd, &rc);
        self.ctx.size = .{
            .w = @as(f32, @floatFromInt(rc.right - rc.left)) / self.ctx.scale,
            .h = @as(f32, @floatFromInt(rc.bottom - rc.top)) / self.ctx.scale,
        };
    }

    fn present(self: *Window) void {
        var ps: w.PAINTSTRUCT = undefined;
        const dc = w.BeginPaint(self.hwnd, &ps) orelse return;
        defer _ = w.EndPaint(self.hwnd, &ps);
        if (self.gpu != null and self.renderGpu()) return;
        if (self.pixmap) |*pm| @import("gdi_present.zig").blit(dc, pm);
    }

    fn handle(self: *Window, msg: u32, wp: w.WPARAM, lp: w.LPARAM) ?w.LRESULT {
        if (uia.handle(self, msg, wp, lp)) |result| return result;
        if (self.ime.handle(self.hwnd, &self.ctx, msg, wp, lp)) |reply| {
            if (reply.redraw) self.frame();
            return reply.result;
        }
        switch (msg) {
            wm_wake => self.frame(),
            0x001a, 0x031a => { // WM_SETTINGCHANGE, WM_THEMECHANGED
                if (self.frame_hooks) |hooks| if (hooks.settings_changed) |notify| {
                    notify(hooks.ptr);
                    self.waker().wake();
                };
                return null;
            },
            w.WM_NCCALCSIZE => {
                if (!self.frameless or wp == 0) return null;
                // The client area takes the whole window. Maximized, Windows places the
                // window past the monitor by its frame width: inset by that much.
                if (w.IsZoomed(self.hwnd) != 0) {
                    const p: *w.NCCALCSIZE_PARAMS = @ptrFromInt(@as(usize, @bitCast(lp)));
                    const dpi = w.GetDpiForWindow(self.hwnd);
                    const f = w.GetSystemMetricsForDpi(w.SM_CXFRAME, dpi) +
                        w.GetSystemMetricsForDpi(w.SM_CXPADDEDBORDER, dpi);
                    p.rgrc[0].left += f;
                    p.rgrc[0].top += f;
                    p.rgrc[0].right -= f;
                    p.rgrc[0].bottom -= f;
                }
                return 0;
            },
            w.WM_NCHITTEST => {
                if (!self.frameless) return null;
                var pt = w.pointOf(lp);
                _ = w.ScreenToClient(self.hwnd, &pt);
                const s = self.ctx.scale;
                const p: types.Point = .{
                    .x = @as(f32, @floatFromInt(pt.x)) / s,
                    .y = @as(f32, @floatFromInt(pt.y)) / s,
                };
                const max = w.IsZoomed(self.hwnd) != 0;
                const c = &self.ctx;
                return frameless.hitTest(p, c.size, max, c.regions.items, c.hits.items);
            },
            w.WM_SETCURSOR => {
                // Only over the client area: borders keep the system's resize arrows.
                if (w.loword(lp) != w.HTCLIENT) return null;
                var pt: w.POINT = undefined;
                if (w.GetCursorPos(&pt) == 0 or w.ScreenToClient(self.hwnd, &pt) == 0) return null;
                const s = self.ctx.scale;
                const p: types.Point = .{
                    .x = @as(f32, @floatFromInt(pt.x)) / s,
                    .y = @as(f32, @floatFromInt(pt.y)) / s,
                };
                var cursor: intent.Cursor = .arrow;
                var hits = std.mem.reverseIterator(self.ctx.hits.items);
                while (hits.next()) |hit| if (hit.rect.contains(p)) {
                    cursor = hit.cursor;
                    break;
                };
                _ = w.SetCursor(self.cursors[@backingInt(cursor)]);
                return 1;
            },
            w.WM_SIZE => {
                self.resized();
                self.frame();
            },
            w.WM_DPICHANGED => {
                self.applyDpi(w.hiword(wp));
                // Move to the rectangle Windows suggests for the new DPI.
                const r: *const w.RECT = @ptrFromInt(@as(usize, @bitCast(lp)));
                const flags = w.SWP_NOZORDER | w.SWP_NOACTIVATE;
                const rw = r.right - r.left;
                const rh = r.bottom - r.top;
                _ = w.SetWindowPos(self.hwnd, null, r.left, r.top, rw, rh, flags);
                self.resized();
                self.frame();
                self.log.info("ui.window.dpi_changed", .{ .dpi = w.hiword(wp) });
            },
            w.WM_PAINT => self.present(),
            w.WM_ERASEBKGND => return 1,
            w.WM_DESTROY => {
                self.closed = true;
                uia.detach(self);
                if (self.ticker) |*ticker| ticker.deinit();
                self.ticker = null;
                self.dropGpu();
                return 0;
            },
            w.WM_LBUTTONDOWN => {
                _ = w.SetCapture(self.hwnd);
                return self.inputMessage(msg, wp, lp);
            },
            w.WM_LBUTTONUP => {
                const r = self.inputMessage(msg, wp, lp);
                _ = w.ReleaseCapture();
                return r;
            },
            w.WM_MOUSEMOVE => {
                if (!self.tracking_leave) {
                    var tme: w.TRACKMOUSEEVENT = .{
                        .dwFlags = w.TME_LEAVE,
                        .hwndTrack = self.hwnd,
                    };
                    _ = w.TrackMouseEvent(&tme);
                    self.tracking_leave = true;
                }
                return self.inputMessage(msg, wp, lp);
            },
            w.WM_MOUSELEAVE => {
                self.tracking_leave = false;
                return self.inputMessage(msg, wp, lp);
            },
            w.WM_MOUSEWHEEL, w.WM_MOUSEHWHEEL => {
                // Wheel positions are in screen coordinates.
                var p = w.pointOf(lp);
                _ = w.ScreenToClient(self.hwnd, &p);
                self.ctx.input.pointer = .{
                    .x = @as(f32, @floatFromInt(p.x)) / self.ctx.scale,
                    .y = @as(f32, @floatFromInt(p.y)) / self.ctx.scale,
                };
                return self.inputMessage(msg, wp, lp);
            },
            ime_api.char => {
                const in = &self.ctx.input;
                if (self.translator.apply(in, w.WM_CHAR, wp, lp, .{})) {
                    in.ime_commit = in.text();
                    self.frame();
                }
                return 0;
            },
            w.WM_KEYDOWN, w.WM_SYSKEYDOWN, w.WM_CHAR, w.WM_CAPTURECHANGED => {
                if (self.inputMessage(msg, wp, lp) == null) return null;
                return 0;
            },
            else => return null,
        }
        return 0;
    }

    fn inputMessage(self: *Window, msg: u32, wp: w.WPARAM, lp: w.LPARAM) ?w.LRESULT {
        if (!self.translator.apply(&self.ctx.input, msg, wp, lp, currentMods())) return null;
        self.frame();
        return 0;
    }
};

fn currentMods() input.Mods {
    const down = struct {
        fn f(vk: i32) bool {
            return w.GetKeyState(vk) < 0;
        }
    }.f;
    return .{
        .shift = down(w.VK_SHIFT),
        .ctrl = down(w.VK_CONTROL),
        .alt = down(w.VK_MENU),
        .super = down(w.VK_LWIN) or down(w.VK_RWIN),
    };
}
fn wndProc(hwnd: w.HWND, msg: u32, wp: w.WPARAM, lp: w.LPARAM) callconv(.winapi) w.LRESULT {
    if (msg == w.WM_NCCREATE) {
        const cs: *const w.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lp)));
        const ptr: isize = @bitCast(@intFromPtr(cs.lpCreateParams));
        _ = w.SetWindowLongPtrW(hwnd, w.GWLP_USERDATA, ptr);
    } else if (msg == w.WM_NCDESTROY) {
        _ = w.SetWindowLongPtrW(hwnd, w.GWLP_USERDATA, 0);
    } else if (windowOf(hwnd)) |self| {
        // During CreateWindowExW the struct is not filled in yet: messages go to the default.
        if (self.ready) if (self.handle(msg, wp, lp)) |r| return r;
    }
    return w.DefWindowProcW(hwnd, msg, wp, lp);
}

fn windowOf(hwnd: w.HWND) ?*Window {
    const v = w.GetWindowLongPtrW(hwnd, w.GWLP_USERDATA);
    if (v == 0) return null;
    return @ptrFromInt(@as(usize, @bitCast(v)));
}

fn cursorId(c: intent.Cursor) usize {
    return switch (c) {
        .arrow => w.IDC_ARROW,
        .hand => w.IDC_HAND,
        .text => w.IDC_IBEAM,
        .resize_ew => w.IDC_SIZEWE,
        .resize_ns => w.IDC_SIZENS,
    };
}
