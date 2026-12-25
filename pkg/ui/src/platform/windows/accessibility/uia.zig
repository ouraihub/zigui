//! Native UIA providers hold only a bridge and an id, never a Window or a frame pointer.
//! COM callbacks may run anywhere; an HWND message executes queries on the creating thread.
const std = @import("std");
const win = std.os.windows;
const w = @import("../system/win32.zig");
const api = @import("uia_api.zig");
const tree = @import("uia_tree.zig");
const context = @import("../../../frame/context.zig");
const types = @import("../../../core/types.zig");
const Window = @import("../window/window.zig").Window;
const Hr = api.Hr;
const Id = types.Id;
const Part = api.Part;
const Ptr = *anyopaque;
const allocator = std.heap.smp_allocator;
var tickets: std.atomic.Value(usize) = .init(1);

const wm_request = w.WM_APP + 2;
const wm_events = w.WM_APP + 3;

pub fn handle(window: *Window, msg: u32, wp: w.WPARAM, lp: w.LPARAM) ?w.LRESULT {
    switch (msg) {
        w.WM_GETOBJECT => {
            if (window.closed or @as(i32, @truncate(lp)) != -25) return null; // UiaRootObjectId
            const bridge = window.automation orelse Bridge.init(window.hwnd) orelse return 0;
            window.automation = bridge;
            return bridge.returnRoot(wp, lp);
        },
        wm_request => {
            if (window.automation) |bridge| bridge.dispatch(window, wp);
            return 0;
        },
        wm_events => {
            if (window.automation) |bridge| bridge.deliver(window, wp != 0);
            return 0;
        },
        w.WM_SETFOCUS, w.WM_KILLFOCUS => if (window.automation) |bridge| {
            bridge.scheduleFocus(window.ctx.focus);
        },
        else => {},
    }
    return null;
}

pub fn detach(window: *Window) void {
    const bridge = window.automation orelse return;
    window.automation = null;
    bridge.detach(window.hwnd);
}

const Operation = union(enum) {
    pattern: struct { kind: i32, out: *?Ptr },
    property: struct { id: i32, out: *api.Variant },
    host: *?Ptr,
    navigate: struct { direction: i32, out: *?Ptr },
    runtime_id: *api.Array,
    bounds: *api.Rect,
    embedded,
    fragment_root: *?Ptr,
    from_point: struct { x: f64, y: f64, out: *?Ptr },
    get_focus: *?Ptr,
    focus,
    invoke,
    toggle,
    toggle_state: *i32,
    set_value: []const u8,
    value: *api.Bstr,
    read_only: *i32,
};
const Request = struct {
    provider: *Provider,
    op: Operation,
    result: Hr = api.unavailable,
    ticket: usize = 0,
    // 0 = queued, 1 = running, 2 = completed.
    state: std.atomic.Value(u32) = .init(0),
    next: ?*Request = null,
};

pub const Bridge = struct {
    refs: std.atomic.Value(u32) = .init(1),
    lock: win.SRWLOCK = .{},
    hwnd: ?w.HWND,
    pending: ?*Request = null,
    // UI thread only below this line.
    root: *Provider,
    focus: ?Id = null,
    invokes: std.ArrayList(Id) = .empty,
    focus_pending: bool = false,
    invoke_pending: bool = false,

    pub fn init(hwnd: w.HWND) ?*Bridge {
        const b = allocator.create(Bridge) catch return null;
        b.* = .{ .hwnd = hwnd, .root = undefined };
        b.root = Provider.create(b, context.root_id, null) orelse {
            allocator.destroy(b);
            return null;
        };
        return b;
    }

    fn acquire(b: *Bridge) void {
        win.ntdll.RtlAcquireSRWLockExclusive(&b.lock);
    }
    fn unlock(b: *Bridge) void {
        win.ntdll.RtlReleaseSRWLockExclusive(&b.lock);
    }

    fn release(b: *Bridge) void {
        if (b.refs.fetchSub(1, .acq_rel) == 1) allocator.destroy(b);
    }

    pub fn returnRoot(b: *Bridge, wp: w.WPARAM, lp: w.LPARAM) w.LRESULT {
        const root = b.root;
        _ = root.retain();
        defer _ = root.release();
        return api.UiaReturnRawElementProvider(b.hwnd.?, wp, lp, root.part(.simple));
    }

    pub fn detach(b: *Bridge, hwnd: w.HWND) void {
        b.acquire();
        b.hwnd = null;
        b.pending = null;
        b.unlock();
        b.invokes.deinit(allocator);
        _ = api.UiaReturnRawElementProvider(hwnd, 0, 0, null);
        _ = b.root.release();
        b.release();
    }

    fn call(b: *Bridge, r: *Request) Hr {
        b.acquire();
        const hwnd = b.hwnd orelse {
            b.unlock();
            return api.unavailable;
        };
        r.next = b.pending;
        r.ticket = tickets.fetchAdd(1, .monotonic);
        b.pending = r;
        b.unlock();
        // A ticket, never a pointer, crosses the HWND boundary. Tickets also prevent a
        // recycled HWND from consuming a request for the destroyed window.
        _ = w.SendMessageW(hwnd, wm_request, r.ticket, 0);
        b.acquire();
        _ = b.take(r.ticket);
        b.unlock();
        // If Windows or a reentrant handler replied early, the output is still borrowed
        // until the actual dispatch completes. The bridge lock protects the final wake.
        const running: u32 = 1;
        while (r.state.load(.acquire) == running) _ = win.ntdll.RtlWaitOnAddress(&r.state, &running, @sizeOf(u32), null);
        b.acquire();
        b.unlock();
        return r.result;
    }

    // Remove a registered request without trusting the message's arguments as pointers.
    fn take(b: *Bridge, key: usize) ?*Request {
        var link = &b.pending;
        while (link.*) |r| {
            if (r.ticket == key) {
                link.* = r.next;
                return r;
            }
            link = &r.next;
        }
        return null;
    }

    pub fn dispatch(b: *Bridge, window: *Window, key: usize) void {
        b.acquire();
        const request = b.take(key);
        if (request) |r| r.state.store(1, .release);
        b.unlock();
        if (request) |r| {
            r.result = execute(r, window);
            b.acquire();
            r.state.store(2, .release);
            win.ntdll.RtlWakeAddressSingle(&r.state);
            b.unlock();
        }
    }

    pub fn afterFrame(b: *Bridge, id: Id) void {
        b.scheduleFocus(id);
        _ = b.postInvoke();
    }

    fn postInvoke(b: *Bridge) bool {
        const hwnd = b.hwnd orelse return false;
        if (!b.invoke_pending and b.invokes.items.len != 0) {
            b.invoke_pending = w.PostMessageW(hwnd, wm_events, 1, 0) != 0;
            return b.invoke_pending;
        }
        return true;
    }

    pub fn scheduleFocus(b: *Bridge, id: Id) void {
        const hwnd = b.hwnd orelse return;
        const next = if (w.GetFocus() == hwnd) id else null;
        if (next == b.focus) return;
        b.focus = next;
        if (next != null and !b.focus_pending) b.focus_pending = w.PostMessageW(hwnd, wm_events, 0, 0) != 0;
    }

    pub fn deliver(b: *Bridge, window: *Window, invoke: bool) void {
        _ = b.refs.fetchAdd(1, .monotonic);
        defer b.release();
        // Posted so UIA callbacks and application code aren't invoked inside a SendMessage.
        if (invoke) {
            b.invoke_pending = false;
            if (window.building) return; // afterFrame will post it again
            if (b.invokes.items.len == 0) return;
            const id = b.invokes.orderedRemove(0);
            defer _ = b.postInvoke();
            const index = tree.find(&window.ctx, id) orelse return;
            const n = window.ctx.node(index).*;
            if (n.semantic != .button or tree.disabled(n)) return;
            const provider = if (api.UiaClientsAreListening() != 0) Provider.create(b, id, .invoke) else null;
            defer if (provider) |p| {
                _ = p.release();
            };
            window.ctx.clicked = id;
            window.frame();
            if (b.hwnd != null) {
                if (provider) |p| _ = api.UiaRaiseAutomationEvent(p.part(.simple), 20009);
            }
            return;
        }
        b.focus_pending = false;
        const id = b.focus orelse return;
        if (window.building or api.UiaClientsAreListening() == 0) return;
        const p = if (tree.find(&window.ctx, id)) |i|
            Provider.create(b, id, tree.pattern(window.ctx.node(i).*)) orelse return
        else blk: {
            _ = b.root.retain();
            break :blk b.root;
        };
        defer _ = p.release();
        _ = api.UiaRaiseAutomationEvent(p.part(.simple), 20005);
    }

    fn fragment(b: *Bridge, c: *context.Context, index: u32, out: *?Ptr) Hr {
        if (index == context.none) return api.ok;
        const p = if (index == 0) blk: {
            _ = b.root.retain();
            break :blk b.root;
        } else p: {
            const n = c.node(index).*;
            break :p Provider.create(b, n.id, tree.pattern(n)) orelse return api.out_of_memory;
        };
        out.* = p.part(.fragment);
        return api.ok;
    }
};

fn execute(r: *Request, window: *Window) Hr {
    if (window.building or window.closed) return api.unavailable;
    const p = r.provider;
    const b = p.bridge;
    const c = &window.ctx;
    const hwnd = window.hwnd;
    if (r.op == .host) return if (p.id == context.root_id) api.UiaHostProviderFromHwnd(hwnd, r.op.host) else api.ok;
    const i = tree.find(c, p.id) orelse return api.unavailable;
    const n = c.node(i).*;
    const pattern = tree.pattern(n);
    switch (r.op) {
        .host => unreachable,
        .pattern => |v| {
            const wanted: Part = switch (v.kind) {
                10000 => .invoke,
                10002 => .value,
                10015 => .toggle,
                else => return api.ok,
            };
            if (pattern != wanted) return api.ok;
            const with_pattern = if (p.kind == wanted) keep: {
                _ = p.retain();
                break :keep p;
            } else Provider.create(b, n.id, wanted) orelse return api.out_of_memory;
            v.out.* = with_pattern.part(wanted);
        },
        .property => |v| return tree.property(c, hwnd, i, v.id, v.out),
        .navigate => |v| return b.fragment(c, tree.navigate(c, i, v.direction), v.out),
        .runtime_id => |out| return runtimeId(p.id, out),
        .bounds => |out| {
            const rect = tree.rect(c, i);
            var origin: w.POINT = .{ .x = 0, .y = 0 };
            if (!rect.isEmpty() and w.ClientToScreen(hwnd, &origin) != 0) out.* = .{
                .left = @as(f64, @floatFromInt(origin.x)) + @as(f64, rect.x) * c.scale,
                .top = @as(f64, @floatFromInt(origin.y)) + @as(f64, rect.y) * c.scale,
                .width = @as(f64, rect.w) * c.scale,
                .height = @as(f64, rect.h) * c.scale,
            };
        },
        .embedded => {},
        .fragment_root => |out| {
            _ = b.root.retain();
            out.* = b.root.part(.root);
        },
        .from_point => |v| {
            var origin: w.POINT = .{ .x = 0, .y = 0 };
            if (w.IsWindowVisible(hwnd) == 0 or w.ClientToScreen(hwnd, &origin) == 0) return api.ok;
            return b.fragment(c, tree.fromPoint(c, .{
                .x = @floatCast((v.x - @as(f64, @floatFromInt(origin.x))) / c.scale),
                .y = @floatCast((v.y - @as(f64, @floatFromInt(origin.y))) / c.scale),
            }), v.out);
        },
        .get_focus => |out| if (w.GetFocus() == hwnd) return b.fragment(c, tree.find(c, c.focus) orelse 0, out),
        .focus => {
            if (tree.disabled(n)) return api.disabled;
            if (i != 0 and std.mem.indexOfScalar(Id, c.focus_order.items, n.id) == null) return api.unsupported;
            if (i != 0 or c.modal_scope == context.none) c.focus = if (i == 0) 0 else n.id;
            _ = w.SetFocus(hwnd);
            if (window.closed) return api.unavailable;
            window.frame();
        },
        .invoke => {
            if (pattern != .invoke) return api.unsupported;
            if (tree.disabled(n)) return api.disabled;
            b.invokes.append(allocator, n.id) catch return api.out_of_memory;
            if (!b.postInvoke()) {
                _ = b.invokes.pop();
                return api.unavailable;
            }
        },
        .toggle => {
            if (pattern != .toggle) return api.unsupported;
            c.clicked = n.id;
            window.frame();
        },
        .toggle_state => |out| {
            if (pattern != .toggle) return api.unsupported;
            out.* = @intFromBool(if (n.semantic == .checkbox) n.semantic.checkbox else n.semantic.toggle);
        },
        .set_value => |text| {
            if (pattern != .value) return api.unsupported;
            if (n.semantic.textbox.read_only) return api.unsupported;
            var edit: context.AccessibleEdit = .{ .id = n.id, .text = text };
            c.accessible_edit = &edit;
            window.frame();
            c.accessible_edit = null;
            (edit.result orelse return api.unavailable) catch |err| return switch (err) {
                error.OutOfMemory => api.out_of_memory,
                else => api.invalid_arg,
            };
        },
        .value => |out| {
            if (pattern != .value) return api.unsupported;
            return tree.string(n.semantic.textbox.value.?, out);
        },
        .read_only => |out| {
            if (pattern != .value) return api.unsupported;
            out.* = @intFromBool(n.semantic.textbox.read_only);
        },
    }
    return api.ok;
}

fn runtimeId(id: Id, out: *api.Array) Hr {
    if (id == context.root_id) return api.ok; // use the HWND host's runtime id
    const words = [_]u32{ 3, @truncate(id >> 32), @truncate(id) }; // UiaAppendRuntimeId
    const array = api.SafeArrayCreateVector(3, 0, words.len) orelse return api.out_of_memory;
    for (&words, 0..) |*word, i| {
        const index: i32 = @intCast(i);
        const hr = api.SafeArrayPutElement(array, &index, word);
        if (hr < 0) {
            _ = api.SafeArrayDestroy(array);
            return hr;
        }
    }
    out.* = array;
    return api.ok;
}

const Provider = struct {
    refs: std.atomic.Value(u32) = .init(1),
    bridge: *Bridge,
    id: Id,
    kind: ?Part,
    simple: *const api.Simple = &simple_vt,
    fragment: *const api.Fragment = &fragment_vt,
    root: *const api.Root = &root_vt,
    invoke: *const api.Invoke = &invoke_vt,
    toggle: *const api.Toggle = &toggle_vt,
    value: *const api.Value = &value_vt,

    fn create(b: *Bridge, id: Id, kind: ?Part) ?*Provider {
        const p = allocator.create(Provider) catch return null;
        p.* = .{ .bridge = b, .id = id, .kind = kind };
        _ = b.refs.fetchAdd(1, .monotonic);
        return p;
    }
    fn retain(p: *Provider) u32 {
        return p.refs.fetchAdd(1, .monotonic) + 1;
    }
    fn release(p: *Provider) u32 {
        const prev = p.refs.fetchSub(1, .acq_rel);
        if (prev == 1) {
            const b = p.bridge;
            allocator.destroy(p);
            b.release();
        }
        return prev - 1;
    }
    pub fn of(comptime field: Part, self: Ptr) *Provider {
        const name = @tagName(field);
        return @alignCast(@fieldParentPtr(name, @as(*@FieldType(Provider, name), @ptrCast(@alignCast(self)))));
    }
    fn part(p: *Provider, which: Part) Ptr {
        return switch (which) {
            inline else => |f| @ptrCast(&@field(p, @tagName(f))),
        };
    }
    pub fn request(p: *Provider, op: Operation) Hr {
        var r: Request = .{ .provider = p, .op = op };
        return p.bridge.call(&r);
    }

    fn base(comptime field: Part) api.Unknown {
        return .{ .query = struct {
            fn call(self: Ptr, iid: *const win.GUID, out: *?Ptr) callconv(.winapi) Hr {
                const p = of(field, self);
                out.* = null;
                if (std.meta.eql(iid.*, api.unknown)) {
                    out.* = p.part(.simple);
                } else {
                    inline for (comptime std.meta.tags(Part)) |f| {
                        const allowed = f == .simple or f == .fragment or
                            (f == .root and p.id == context.root_id) or p.kind == f;
                        if (std.meta.eql(iid.*, comptime api.iid(f)) and allowed) {
                            out.* = p.part(f);
                        }
                    }
                }
                if (out.* == null) return api.no_interface;
                _ = p.retain();
                return api.ok;
            }
        }.call, .addRef = struct {
            fn call(self: Ptr) callconv(.winapi) u32 {
                return of(field, self).retain();
            }
        }.call, .release = struct {
            fn call(self: Ptr) callconv(.winapi) u32 {
                return of(field, self).release();
            }
        }.call };
    }
};

const callbacks = @import("uia_callbacks.zig").Callbacks(Provider);
const simple_vt: api.Simple = .{ .base = Provider.base(.simple), .options = callbacks.options, .pattern = callbacks.pattern, .property = callbacks.property, .host = callbacks.host };
const fragment_vt: api.Fragment = .{ .base = Provider.base(.fragment), .navigate = callbacks.navigate, .runtimeId = callbacks.runtimeId, .bounds = callbacks.bounds, .embedded = callbacks.embedded, .focus = callbacks.focus, .root = callbacks.root };
const root_vt: api.Root = .{ .base = Provider.base(.root), .fromPoint = callbacks.fromPoint, .getFocus = callbacks.getFocus };
const invoke_vt: api.Invoke = .{ .base = Provider.base(.invoke), .invoke = callbacks.invoke };
const toggle_vt: api.Toggle = .{ .base = Provider.base(.toggle), .toggle = callbacks.toggle, .state = callbacks.state };
const value_vt: api.Value = .{ .base = Provider.base(.value), .set = callbacks.set, .get = callbacks.get, .readOnly = callbacks.readOnly };
