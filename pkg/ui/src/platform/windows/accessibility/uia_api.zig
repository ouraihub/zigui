//! UIAutomationCore and Ole Automation ABI used by the window provider.
const w = @import("../system/win32.zig");
const GUID = @import("std").os.windows.GUID;

pub const Hr = i32;
pub const ok: Hr = 0;
pub const no_interface: Hr = @bitCast(@as(u32, 0x80004002));
pub const out_of_memory: Hr = @bitCast(@as(u32, 0x8007000e));
pub const invalid_arg: Hr = @bitCast(@as(u32, 0x80070057));
pub const disabled: Hr = @bitCast(@as(u32, 0x80040200));
pub const unavailable: Hr = @bitCast(@as(u32, 0x80040201));
pub const unsupported: Hr = @bitCast(@as(u32, 0x80040204));
pub const Bstr = ?[*:0]u16;
pub const Array = ?*opaque {};
pub const Rect = extern struct { left: f64 = 0, top: f64 = 0, width: f64 = 0, height: f64 = 0 };
pub const Variant = extern struct {
    vt: u16 = 0,
    reserved: [3]u16 = @splat(0),
    data: extern union {
        integer: i32,
        boolean: i16,
        string: Bstr,
        double: f64,
        record: [2]?*anyopaque,
    } = .{ .record = @splat(null) },
};

pub const Part = enum { simple, fragment, root, invoke, toggle, value };
pub const unknown = GUID.parse("{00000000-0000-0000-c000-000000000046}");
pub fn iid(comptime part: Part) GUID {
    return GUID.parse(switch (part) {
        .simple => "{d6dd68d1-86fd-4332-8666-9abedea2d24c}",
        .fragment => "{f7063da8-8359-439c-9297-bbc5299a7d87}",
        .root => "{620ce2a5-ab8f-40a9-86cb-de3c75599b58}",
        .invoke => "{54fcb24b-e18e-47a2-b4d3-eccbe77599a2}",
        .toggle => "{56d00bd0-c4f4-433c-a836-1a52a57e0892}",
        .value => "{c7935180-6fb3-4201-b174-7df73adbf64a}",
    });
}

// All interface pointers are addresses of a vtable pointer. These common slots take that
// address as their first argument, including when called through the controlling IUnknown.
const Self = *anyopaque;
pub const Unknown = extern struct {
    query: *const fn (Self, *const GUID, *?Self) callconv(.winapi) Hr,
    addRef: *const fn (Self) callconv(.winapi) u32,
    release: *const fn (Self) callconv(.winapi) u32,
};
pub const Simple = extern struct {
    base: Unknown,
    options: *const fn (Self, *i32) callconv(.winapi) Hr,
    pattern: *const fn (Self, i32, *?Self) callconv(.winapi) Hr,
    property: *const fn (Self, i32, *Variant) callconv(.winapi) Hr,
    host: *const fn (Self, *?Self) callconv(.winapi) Hr,
};
pub const Fragment = extern struct {
    base: Unknown,
    navigate: *const fn (Self, i32, *?Self) callconv(.winapi) Hr,
    runtimeId: *const fn (Self, *Array) callconv(.winapi) Hr,
    bounds: *const fn (Self, *Rect) callconv(.winapi) Hr,
    embedded: *const fn (Self, *Array) callconv(.winapi) Hr,
    focus: *const fn (Self) callconv(.winapi) Hr,
    root: *const fn (Self, *?Self) callconv(.winapi) Hr,
};
pub const Root = extern struct {
    base: Unknown,
    fromPoint: *const fn (Self, f64, f64, *?Self) callconv(.winapi) Hr,
    getFocus: *const fn (Self, *?Self) callconv(.winapi) Hr,
};
pub const Invoke = extern struct {
    base: Unknown,
    invoke: *const fn (Self) callconv(.winapi) Hr,
};
pub const Toggle = extern struct {
    base: Unknown,
    toggle: *const fn (Self) callconv(.winapi) Hr,
    state: *const fn (Self, *i32) callconv(.winapi) Hr,
};
pub const Value = extern struct {
    base: Unknown,
    set: *const fn (Self, ?[*:0]const u16) callconv(.winapi) Hr,
    get: *const fn (Self, *Bstr) callconv(.winapi) Hr,
    readOnly: *const fn (Self, *w.BOOL) callconv(.winapi) Hr,
};

pub extern "uiautomationcore" fn UiaReturnRawElementProvider(w.HWND, w.WPARAM, w.LPARAM, ?Self) callconv(.winapi) w.LRESULT;
pub extern "uiautomationcore" fn UiaHostProviderFromHwnd(w.HWND, *?Self) callconv(.winapi) Hr;
pub extern "uiautomationcore" fn UiaClientsAreListening() callconv(.winapi) w.BOOL;
pub extern "uiautomationcore" fn UiaRaiseAutomationEvent(Self, i32) callconv(.winapi) Hr;
pub extern "oleaut32" fn SysAllocStringLen(?[*]const u16, u32) callconv(.winapi) Bstr;
pub extern "oleaut32" fn SafeArrayCreateVector(u16, i32, u32) callconv(.winapi) Array;
pub extern "oleaut32" fn SafeArrayPutElement(Array, *const i32, *const anyopaque) callconv(.winapi) Hr;
pub extern "oleaut32" fn SafeArrayDestroy(Array) callconv(.winapi) Hr;
