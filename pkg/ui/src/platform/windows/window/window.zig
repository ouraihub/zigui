//! A Win32 window that runs a view: Per-Monitor V2 DPI, input translated to points, frames
//! rendered by D3D11, with CPU rasterization and GDI when the GPU backend is unavailable.
//! Frames run only on input, resize, DPI change or `wake`; an idle window waits in
//! GetMessage and uses no CPU.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("zigui_base");
const w = @import("../system/win32.zig");
const translate = @import("../input/translate.zig");
const startup = @import("startup.zig");
const geometry = @import("geometry.zig");
const native_input = @import("input.zig").Input(Window);
const messages = @import("dispatch.zig").Dispatch(Window, Window.handle);
const window_class = @import("class.zig");
const placement_mod = @import("placement.zig");
const rendering = @import("render.zig");
const Ime = @import("../input/ime.zig").Ime;
const Ticker = @import("ticker.zig").Ticker;
const SystemClipboard = @import("../input/clipboard.zig").SystemClipboard;
const intent = @import("../../../core/intent.zig");
const context = @import("../../../frame/context.zig");
const text_mod = @import("../../../text/system.zig");
const types = @import("../../../core/types.zig");
const Pixmap = @import("../../../render/png.zig").Pixmap;
const Theme = @import("../../../core/theme.zig").Theme;
const d3d = @import("../render/d3d11.zig");
const uia = @import("../accessibility/uia.zig");
const file_drop = @import("../system/file_drop.zig");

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
    pub const Presentation = startup.Presentation;
    pub const StartupPhase = startup.StartupPhase;
    pub const FramePart = startup.FramePart;
    pub const StartupEvent = startup.StartupEvent;
    pub const StartupObserver = startup.StartupObserver;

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
        if (opts.startup_observer) |observer| {
            observer.notify(observer.ptr, .{ .phase = .window_setup });
        }
        // Fails harmlessly when already set (by a manifest or an earlier window).
        _ = w.SetProcessDpiAwarenessContext(w.per_monitor_aware_v2);
        const inst = w.GetModuleHandleW(null);
        try window_class.register(inst, messages.wndProc);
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
        native_input.loadCursors(self);
        self.ctx.theme = opts.theme;
        self.ctx.log = opts.log;
        errdefer self.ctx.deinit();
        var title_buf: [256]u16 = undefined;
        const title = window_class.utf16z(&title_buf, opts.title);
        const style = if (opts.frameless)
            w.WS_OVERLAPPEDWINDOW & ~w.WS_CAPTION
        else
            w.WS_OVERLAPPEDWINDOW;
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
        geometry.applyDpi(&self.ctx, &self.translator, w.GetDpiForWindow(hwnd));
        self.startupEvent(.{ .phase = .place_window });
        placement_mod.apply(hwnd, style, opts.frameless, opts.size, placement);
        self.startupEvent(.{ .phase = .gpu_init });
        if (self.gpu_driver != null) {
            const opened = rendering.openGpu(self, if (self.startup_initializing)
                .{ .ptr = self, .notify = gpuInitEvent }
            else
                null);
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
        self.log.info("ui.window.created", .{
            .dpi = w.GetDpiForWindow(hwnd),
            .frameless = opts.frameless,
        });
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
        startup.framePart(observer, .view, .begin);
        self.ctx.runFrame(self.view);
        startup.framePart(observer, .view, .end);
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
        if (w.SetWindowTextW(self.hwnd, window_class.utf16z(&buf, text)) != 0) {
            self.title_hash = hash;
        }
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
            messages.dispatch(self, &msg);
        }
    }

    /// Handles the messages already queued, without waiting; for tests.
    pub fn pump(self: *Window) void {
        var msg: w.MSG = undefined;
        while (!self.closed and w.PeekMessageW(&msg, null, 0, 0, w.PM_REMOVE) != 0) {
            messages.dispatch(self, &msg);
        }
    }

    /// Shows the system path chooser; caller owns the result, null means cancel.
    /// Blocks until it closes. Call between frames, not while building.
    pub fn pickPath(
        self: *Window,
        gpa: Allocator,
        title: []const u8,
        kind: @import("../system/file_dialog.zig").Kind,
    ) @import("../system/file_dialog.zig").Error!?[]u8 {
        std.debug.assert(!self.building);
        if (self.picking_path) return error.DialogFailed;
        self.picking_path = true;
        defer self.picking_path = false;
        _ = w.ReleaseCapture();
        return @import("../system/file_dialog.zig").pick(gpa, self.hwnd, title, kind);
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
            startup.framePart(observer, .before, .begin);
            hooks.before(hooks.ptr);
            startup.framePart(observer, .before, .end);
        }
        self.buildView(observer);
        native_input.afterView(self);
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
            startup.framePart(observer, .cpu, .begin);
            rendering.renderCpu(self);
            startup.framePart(observer, .cpu, .end);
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
            startup.framePart(observer, .after, .begin);
            hooks.after(hooks.ptr);
            startup.framePart(observer, .after, .end);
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

    fn handle(self: *Window, msg: u32, wp: w.WPARAM, lp: w.LPARAM) ?w.LRESULT {
        if (uia.handle(self, msg, wp, lp)) |result| return result;
        if (msg == w.WM_KILLFOCUS) native_input.showPointer(self);
        if (self.ime.handle(self.hwnd, &self.ctx, msg, wp, lp)) |reply| {
            if (reply.redraw or msg == w.WM_KILLFOCUS) self.waker().wake();
            return reply.result;
        }
        switch (msg) {
            wm_wake => self.frame(),
            file_drop.message => {
                const hooks = self.frame_hooks;
                const accept = !self.building and !self.picking_path and !self.closed;
                file_drop.receive(
                    self.gpa,
                    wp,
                    self.ctx.scale,
                    if (hooks) |h| h.ptr else null,
                    if (accept and hooks != null) hooks.?.files_dropped else null,
                );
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
            w.WM_NCCALCSIZE, w.WM_NCHITTEST => {
                if (!self.frameless) return null;
                return geometry.nonClient(self.hwnd, &self.ctx, msg, wp, lp);
            },
            w.WM_SIZE => {
                geometry.resized(self.hwnd, &self.ctx);
                self.frame();
            },
            w.WM_DPICHANGED => {
                geometry.applyDpi(&self.ctx, &self.translator, w.hiword(wp));
                geometry.moveToSuggested(self.hwnd, lp);
                geometry.resized(self.hwnd, &self.ctx);
                self.frame();
                self.log.info("ui.window.dpi_changed", .{ .dpi = w.hiword(wp) });
            },
            w.WM_PAINT => {
                const result = rendering.present(self);
                const visible = self.frames != 0 and self.canPresent();
                if (self.frame_hooks) |hooks| if (hooks.painted) |painted| {
                    painted(hooks.ptr, result != null and visible);
                };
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
                if (self.frame_hooks) |hooks| if (hooks.before_destroy) |notify| {
                    notify(hooks.ptr);
                };
                self.closed = true;
                uia.detach(self);
                if (self.ticker) |*ticker| ticker.deinit();
                self.ticker = null;
                rendering.dropGpu(self);
                return 0;
            },
            else => return native_input.handle(self, msg, wp, lp),
        }
        return 0;
    }
};
