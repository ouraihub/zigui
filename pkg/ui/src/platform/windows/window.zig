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
const placement_mod = @import("window_placement.zig");
const rendering = @import("window_render.zig");
const Ime = @import("ime.zig").Ime;
const ime_api = @import("ime_api.zig");
const Ticker = @import("ticker.zig").Ticker;
const SystemClipboard = @import("clipboard.zig").SystemClipboard;
const intent = @import("../../intent.zig");
const context = @import("../../context.zig");
const text_mod = @import("../../text.zig");
const types = @import("../../types.zig");
const input = @import("../../input.zig");
const Pixmap = @import("../../png.zig").Pixmap;
const Theme = @import("../../theme.zig").Theme;
const d3d = @import("d3d11.zig");
const uia = @import("uia.zig");
const file_drop = @import("file_drop.zig");

pub const Options = struct {
    title: [:0]const u8 = "zigui",
    /// Logical points; scaled by the monitor's DPI.
    size: types.Size = .{ .w = 640, .h = 400 },
    /// Hidden windows still get messages and draw; tests use them.
    visible: bool = true,
    theme: Theme = .light,
    log: base.Logger = .disabled,
    /// The view draws its own title bar (`ui.titleBar`) and declares where it drags.
    /// Windows keeps the native side and bottom frame for decoration and resizing.
    frameless: bool = false,
    owner: ?*Window = null,
    /// At creation, center on the owner's window and fit its monitor's work area.
    center_on_owner: bool = false,
    /// Needed for animation frames; null leaves `ctx.animate` without effect.
    io: ?std.Io = null,
    /// Null selects CPU/GDI; `.auto` tries hardware and then WARP.
    gpu: ?d3d.Driver = .auto,
    /// UI-thread callbacks run outside view construction, with host-owned context.
    frame_hooks: ?FrameHooks = null,
    /// Opt-in UI-thread checkpoints; borrowed until the first visible content submission.
    startup_observer: ?Window.StartupObserver = null,
};

pub const FrameHooks = struct {
    ptr: *anyopaque,
    before: *const fn (*anyopaque) void,
    after: *const fn (*anyopaque) void,
    /// Called after a paint attempt; `visible` means a frame was submitted to a visible HWND.
    painted: ?*const fn (*anyopaque, bool) void = null,
    settings_changed: ?*const fn (*anyopaque) void = null,
    /// Return false to defer a user close request. Programmatic teardown is unaffected.
    allow_close: ?*const fn (*anyopaque) bool = null,
    /// Releases host-owned wake sources before the native window is destroyed.
    before_destroy: ?*const fn (*anyopaque) void = null,
    files_dropped: ?file_drop.Callback = null,
};

pub const Error = error{ WindowCreateFailed, OutOfMemory };

const wm_wake = w.WM_APP + 1;
const frame_timer = 1;

pub const Window = struct {
    pub const Presentation = enum { hardware, warp, gdi };
    pub const StartupPhase = enum { window_setup, create_hwnd, bind_hwnd, place_window, gpu_init, first_gdi_frame, start_ticker, show_window, window_created_log };
    pub const FramePart = enum { before, view, cpu, after };
    pub const StartupEvent = union(enum) {
        phase: StartupPhase,
        gpu: d3d.InitObserver.Event,
        init_done,
        frame_part: struct { part: FramePart, edge: enum { begin, end } },
        frame,
        view_begin,
        view_end,
        cpu_begin,
        cpu_end,
        shown,
        presented: Presentation,
    };
    pub const StartupObserver = struct { ptr: *anyopaque, notify: *const fn (*anyopaque, StartupEvent) void };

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
    pointer_hidden: bool = false,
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
    /// The hidden seed HWND still handles geometry messages while selecting its renderer.
    waiting_for_renderer: bool = false,
    picking_path: bool = false,
    frame_hooks: ?FrameHooks,
    startup_observer: ?StartupObserver = null,
    startup_initializing: bool = false,
    startup_presented: bool = false,
    title_hash: ?u64 = null,

    /// Creates the window. `self` must stay at this address until `deinit` (the window
    /// procedure finds it through the HWND).
    pub fn init(
        self: *Window,
        gpa: Allocator,
        text: text_mod.TextSystem,
        view: context.View,
        opts: Options,
    ) Error!void {
        if (opts.startup_observer) |observer| observer.notify(observer.ptr, .{ .phase = .window_setup });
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
            .waiting_for_renderer = opts.gpu != null,
            .frame_hooks = opts.frame_hooks,
            .startup_observer = opts.startup_observer,
            .startup_initializing = opts.startup_observer != null,
        };
        for (&self.cursors, 0..) |*cur, i| {
            cur.* = w.LoadCursorW(null, cursorId(@fromBackingInt(@intCast(i))));
        }
        self.ctx.theme = opts.theme;
        self.ctx.log = opts.log;
        errdefer self.ctx.deinit();
        var title_buf: [256]u16 = undefined;
        const title = window_class.utf16z(&title_buf, opts.title);
        const style = if (opts.frameless) w.WS_OVERLAPPEDWINDOW & ~w.WS_CAPTION else w.WS_OVERLAPPEDWINDOW;
        const owner_hwnd = if (opts.owner) |owner| owner.hwnd else null;
        const placement = if (opts.center_on_owner)
            placement_mod.OwnedPlacement.forOwner(owner_hwnd)
        else
            null;
        const seed = if (placement) |p| p.seed() else w.POINT{
            .x = w.CW_USEDEFAULT,
            .y = w.CW_USEDEFAULT,
        };
        self.startupEvent(.{ .phase = .create_hwnd });
        const hwnd = w.CreateWindowExW(
            0,
            window_class.name,
            title,
            style,
            seed.x,
            seed.y,
            100,
            100,
            owner_hwnd,
            null,
            inst,
            self,
        ) orelse {
            self.log.err("ui.window.create_failed", .{ .win32_error = w.GetLastError() });
            return error.WindowCreateFailed;
        };
        self.hwnd = hwnd;
        self.ready = true;
        self.startupEvent(.{ .phase = .bind_hwnd });
        if (opts.frame_hooks) |hooks| if (hooks.files_dropped != null) file_drop.enable(hwnd);
        self.clip.owner = hwnd;
        self.ctx.clipboard = self.clip.clipboard();
        self.applyDpi(w.GetDpiForWindow(hwnd));
        self.startupEvent(.{ .phase = .place_window });
        placement_mod.apply(hwnd, style, opts.frameless, opts.size, placement);
        self.startupEvent(.{ .phase = .gpu_init });
        if (self.gpu_driver != null) {
            const opened = rendering.openGpu(self, if (self.startup_initializing) .{ .ptr = self, .notify = gpuInitEvent } else null);
            self.waiting_for_renderer = false;
            if (!opened) {
                // GDI needs a pixmap before painting; build it once at the final size.
                self.startupEvent(.{ .phase = .first_gdi_frame });
                self.frame();
            }
        }
        self.startupEvent(.{ .phase = .start_ticker });
        if (opts.io) |io| {
            self.ticker = @as(Ticker, undefined);
            self.ticker.?.start(io, self.waker()) catch {
                self.ticker = null;
                self.log.warn("ui.window.ticker_failed", .{});
            };
        }
        self.startupEvent(.{ .phase = .show_window });
        if (opts.visible) {
            _ = w.ShowWindow(hwnd, w.SW_SHOW);
            self.startupEvent(.shown);
        }
        self.startupEvent(.{ .phase = .window_created_log });
        self.log.info("ui.window.created", .{ .dpi = w.GetDpiForWindow(hwnd), .frameless = opts.frameless });
        self.startupEvent(.init_done);
        self.startup_initializing = false;
        if (self.startup_presented) self.startup_observer = null;
    }

    fn startupEvent(self: *Window, event: StartupEvent) void {
        if (self.startup_observer) |observer| observer.notify(observer.ptr, event);
    }

    fn gpuInitEvent(ptr: *anyopaque, event: d3d.InitObserver.Event) void {
        const self: *Window = @ptrCast(@alignCast(ptr));
        self.startupEvent(.{ .gpu = event });
    }

    fn buildView(self: *Window, observer: ?StartupObserver) void {
        if (self.startup_initializing) self.startupEvent(.view_begin);
        if (observer) |o| o.notify(o.ptr, .{ .frame_part = .{ .part = .view, .edge = .begin } });
        self.ctx.runFrame(self.view);
        if (observer) |o| o.notify(o.ptr, .{ .frame_part = .{ .part = .view, .edge = .end } });
        if (self.startup_initializing) self.startupEvent(.view_end);
    }

    /// Destroys the native window while keeping its view context valid for host cleanup.
    pub fn destroy(self: *Window) void {
        if (!self.closed) _ = w.DestroyWindow(self.hwnd);
    }

    /// Destroys the window on its creating thread.
    pub fn deinit(self: *Window) void {
        self.destroy();
        if (self.pixmap) |*p| p.deinit(self.gpa);
        self.ctx.deinit();
        self.ime.deinit(self.gpa);
        self.* = undefined;
    }

    /// Raises an existing window without recreating its view state.
    pub fn activate(self: *Window) void {
        if (self.closed) return;
        _ = w.ShowWindow(self.hwnd, if (w.IsIconic(self.hwnd) != 0) w.SW_RESTORE else w.SW_SHOW);
        _ = w.SetForegroundWindow(self.hwnd);
    }

    pub fn requestClose(self: *Window) void {
        if (!self.closed) self.act(.close);
    }

    /// Updates the caption and taskbar text on the window thread.
    pub fn setTitle(self: *Window, text: []const u8) void {
        if (self.closed) return;
        const hash = std.hash.Wyhash.hash(0, text);
        if (self.title_hash == hash) return;
        var buf: [1025]u16 = undefined;
        if (w.SetWindowTextW(self.hwnd, window_class.utf16z(&buf, text)) != 0) self.title_hash = hash;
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
            const target = messageWindow(&msg) orelse self;
            target.ime.dispatch(target.hwnd, &msg);
        }
    }

    /// Handles the messages already queued, without waiting; for tests.
    pub fn pump(self: *Window) void {
        var msg: w.MSG = undefined;
        while (!self.closed and w.PeekMessageW(&msg, null, 0, 0, w.PM_REMOVE) != 0) {
            const target = messageWindow(&msg) orelse self;
            target.ime.dispatch(target.hwnd, &msg);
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
        self.frameMeasured(null);
    }

    /// Measures the caller's explicit frame, independently of native startup visibility.
    pub fn frameMeasured(self: *Window, observer: ?StartupObserver) void {
        if (self.closed or self.building or self.waiting_for_renderer) return;
        if (self.startup_initializing) self.startupEvent(.frame);
        self.wake_pending.store(false, .release);
        self.building = true;
        self.ctx.time_ms = w.GetTickCount64();
        self.ctx.window_active = w.GetFocus() == self.hwnd;
        if (self.frame_hooks) |hooks| {
            if (observer) |o| o.notify(o.ptr, .{ .frame_part = .{ .part = .before, .edge = .begin } });
            hooks.before(hooks.ptr);
            if (observer) |o| o.notify(o.ptr, .{ .frame_part = .{ .part = .before, .edge = .end } });
        }
        self.buildView(observer);
        const c = &self.ctx;
        if (c.pointer_hidden_owner != c.focus or !c.window_active or !c.hasNode(c.pointer_hidden_owner)) c.pointer_hidden_owner = 0;
        if (c.pointer_hidden_owner != 0 or self.pointer_hidden) self.syncPointer();
        if (self.ctx.frame_after_ms) |delay| {
            if (w.SetTimer(self.hwnd, frame_timer, delay, null) == 0) {
                // Do not present time-limited content if its expiry frame cannot be armed.
                self.ctx.window_active = false;
                self.buildView(observer);
            }
        } else _ = w.KillTimer(self.hwnd, frame_timer);
        self.building = false;
        if (self.closed) return;
        self.frames += 1;
        self.ime.afterFrame(self.hwnd, &self.ctx);
        if (self.gpu == null) {
            if (self.startup_initializing) self.startupEvent(.cpu_begin);
            if (observer) |o| o.notify(o.ptr, .{ .frame_part = .{ .part = .cpu, .edge = .begin } });
            rendering.renderCpu(self);
            if (observer) |o| o.notify(o.ptr, .{ .frame_part = .{ .part = .cpu, .edge = .end } });
            if (self.startup_initializing) self.startupEvent(.cpu_end);
        }
        _ = w.InvalidateRect(self.hwnd, null, 0);
        if (self.ctx.animating) if (self.ticker) |*t| {
            const output = if (self.gpu) |*gpu| gpu.output() else null;
            t.request(output);
        };
        if (self.ctx.action) |a| self.act(a);
        if (self.automation) |bridge| bridge.afterFrame(self.ctx.focus);
        if (!self.closed and !self.picking_path) if (self.frame_hooks) |hooks| {
            if (observer) |o| o.notify(o.ptr, .{ .frame_part = .{ .part = .after, .edge = .begin } });
            hooks.after(hooks.ptr);
            if (observer) |o| o.notify(o.ptr, .{ .frame_part = .{ .part = .after, .edge = .end } });
        };
    }

    pub fn canPresent(self: *const Window) bool {
        return w.IsWindowVisible(self.hwnd) != 0 and w.IsIconic(self.hwnd) == 0;
    }

    /// Adds a deadline after frame callbacks, without postponing a timer requested by the view.
    pub fn requestFrameAfter(self: *Window, delay_ms: u32) void {
        if (self.closed) return;
        if (self.ctx.frame_after_ms) |earlier| if (earlier <= delay_ms) return;
        _ = w.SetTimer(self.hwnd, frame_timer, delay_ms, null);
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

    fn handle(self: *Window, msg: u32, wp: w.WPARAM, lp: w.LPARAM) ?w.LRESULT {
        if (uia.handle(self, msg, wp, lp)) |result| return result;
        if (msg == w.WM_KILLFOCUS) self.showPointer();
        if (self.ime.handle(self.hwnd, &self.ctx, msg, wp, lp)) |reply| {
            if (reply.redraw or msg == w.WM_KILLFOCUS) self.waker().wake();
            return reply.result;
        }
        switch (msg) {
            wm_wake => self.frame(),
            file_drop.message => {
                const hooks = self.frame_hooks;
                file_drop.receive(self.gpa, wp, self.ctx.scale, if (hooks) |h| h.ptr else null, if (!self.building and !self.picking_path and !self.closed and hooks != null) hooks.?.files_dropped else null);
                return 0;
            },
            w.WM_SETFOCUS => self.frame(),
            w.WM_TIMER => {
                if (wp != frame_timer) return null;
                _ = w.KillTimer(self.hwnd, frame_timer);
                self.frame();
            },
            0x001a, 0x031a => { // WM_SETTINGCHANGE, WM_THEMECHANGED
                if (self.frame_hooks) |hooks| if (hooks.settings_changed) |notify| {
                    notify(hooks.ptr);
                    self.waker().wake();
                };
                return null;
            },
            w.WM_NCCALCSIZE => {
                if (!self.frameless or wp == 0) return null;
                // Match GPUI on Windows: let the OS size the frame, then extend only
                // the top of the client area for the custom title bar.
                const p: *w.NCCALCSIZE_PARAMS = @ptrFromInt(@as(usize, @bitCast(lp)));
                const top = p.rgrc[0].top;
                const result = w.DefWindowProcW(self.hwnd, msg, wp, lp);
                p.rgrc[0].top = top;
                if (w.IsZoomed(self.hwnd) != 0) p.rgrc[0].top += captionResizeHeight(self.hwnd);
                return result;
            },
            w.WM_NCHITTEST => {
                if (!self.frameless) return null;
                const native = w.DefWindowProcW(self.hwnd, msg, wp, lp);
                if (native != w.HTCLIENT) return native;
                var pt = w.pointOf(lp);
                _ = w.ScreenToClient(self.hwnd, &pt);
                const s = self.ctx.scale;
                const p: types.Point = .{
                    .x = @as(f32, @floatFromInt(pt.x)) / s,
                    .y = @as(f32, @floatFromInt(pt.y)) / s,
                };
                const top_resize: f32 = if (w.IsZoomed(self.hwnd) != 0) 0 else @as(f32, @floatFromInt(captionResizeHeight(self.hwnd))) / s;
                const c = &self.ctx;
                return frameless.hitTest(p, top_resize, c.regions.items, c.hits.items);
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
                self.setPointer(p);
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
            w.WM_PAINT => {
                const result = rendering.present(self);
                const visible = self.frames != 0 and self.canPresent();
                if (self.frame_hooks) |hooks| if (hooks.painted) |painted| painted(hooks.ptr, result != null and visible);
                const renderer = result orelse return 0;
                if (self.startup_observer) |observer| {
                    if (!self.startup_presented and visible) {
                        self.startup_presented = true;
                        if (!self.startup_initializing) self.startup_observer = null;
                        observer.notify(observer.ptr, .{ .presented = renderer });
                    }
                }
            },
            w.WM_ERASEBKGND => return 1,
            w.WM_CLOSE => {
                if (self.frame_hooks) |hooks| if (hooks.allow_close) |allow| {
                    if (!allow(hooks.ptr)) return 0;
                };
                return null;
            },
            w.WM_DESTROY => {
                if (self.frame_hooks) |hooks| if (hooks.before_destroy) |notify| notify(hooks.ptr);
                self.closed = true;
                uia.detach(self);
                if (self.ticker) |*ticker| ticker.deinit();
                self.ticker = null;
                rendering.dropGpu(self);
                return 0;
            },
            w.WM_LBUTTONDOWN, w.WM_LBUTTONDBLCLK, w.WM_RBUTTONDOWN, w.WM_MBUTTONDOWN => {
                self.showPointer();
                _ = w.SetCapture(self.hwnd);
                return self.inputMessage(msg, wp, lp);
            },
            w.WM_LBUTTONUP, w.WM_RBUTTONUP, w.WM_MBUTTONUP => {
                const r = self.inputMessage(msg, wp, lp);
                const in = &self.ctx.input;
                if (!in.pointer_down and in.secondary_down == (input.SecondaryButtons{})) _ = w.ReleaseCapture();
                return r;
            },
            w.WM_MOUSEMOVE => {
                self.showPointer();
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
                self.showPointer();
                self.tracking_leave = false;
                return self.inputMessage(msg, wp, lp);
            },
            w.WM_MOUSEWHEEL, w.WM_MOUSEHWHEEL => {
                self.showPointer();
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
            w.WM_SYSCHAR => {
                const c = &self.ctx;
                const mods = currentMods();
                if (c.input.preedit != null or (!mods.alt_gr and (c.focus == 0 or c.focus != c.meta_owner or c.modal_scope != std.math.maxInt(u32)))) return null;
                if (!self.translator.apply(&c.input, msg, wp, lp, mods)) return null;
                self.frame();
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

    fn showPointer(self: *Window) void {
        self.ctx.pointer_hidden_owner = 0;
        if (self.pointer_hidden) self.syncPointer();
    }

    fn syncPointer(self: *Window) void {
        var pt: w.POINT = undefined;
        if (w.GetCursorPos(&pt) == 0 or WindowFromPoint(pt) != self.hwnd or w.ScreenToClient(self.hwnd, &pt) == 0) return;
        var client: w.RECT = undefined;
        if (w.GetClientRect(self.hwnd, &client) == 0 or pt.x < client.left or pt.y < client.top or pt.x >= client.right or pt.y >= client.bottom) return;
        const scale = self.ctx.scale;
        self.setPointer(.{ .x = @as(f32, @floatFromInt(pt.x)) / scale, .y = @as(f32, @floatFromInt(pt.y)) / scale });
    }

    fn setPointer(self: *Window, p: types.Point) void {
        var cursor: intent.Cursor = .arrow;
        self.pointer_hidden = false;
        var hits = std.mem.reverseIterator(self.ctx.hits.items);
        while (hits.next()) |hit| if (hit.rect.contains(p)) {
            cursor = hit.cursor;
            self.pointer_hidden = self.ctx.pointer_hidden_owner == hit.id;
            break;
        };
        _ = w.SetCursor(if (self.pointer_hidden) null else self.cursors[@backingInt(cursor)]);
    }

    fn inputMessage(self: *Window, msg: u32, wp: w.WPARAM, lp: w.LPARAM) ?w.LRESULT {
        const c = &self.ctx;
        self.translator.alt_keydown = c.focus == 0 or c.focus != c.meta_owner;
        if (!self.translator.apply(&self.ctx.input, msg, wp, lp, currentMods())) return null;
        self.frame();
        return 0;
    }
};

extern "user32" fn WindowFromPoint(w.POINT) callconv(.winapi) ?w.HWND;

fn captionResizeHeight(hwnd: w.HWND) i32 {
    const dpi = w.GetDpiForWindow(hwnd);
    return w.GetSystemMetricsForDpi(w.SM_CYFRAME, dpi) + w.GetSystemMetricsForDpi(w.SM_CXPADDEDBORDER, dpi);
}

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
        .alt_gr = down(w.VK_RMENU) and down(w.VK_CONTROL),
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

fn messageWindow(msg: *const w.MSG) ?*Window {
    const hwnd = msg.hwnd orelse return null;
    // User data from system dialogs or another window class is not a Window pointer.
    var name: [32]u16 = undefined;
    const len = w.GetClassNameW(hwnd, &name, name.len);
    if (len <= 0 or !std.mem.eql(u16, name[0..@intCast(len)], window_class.name[0..window_class.name.len])) return null;
    return windowOf(hwnd);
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
