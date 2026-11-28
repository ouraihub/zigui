//! Manual acceptance still requires Narrator in a visible demo. This test keeps its HWND
//! hidden and uses a real UIAutomationCore client on a separate COM MTA thread.
const std = @import("std");
const ui = @import("zigui_ui");
const testing = std.testing;
const Guid = std.os.windows.GUID;
const Obj = *extern struct { vtable: [*]const *const anyopaque };
const Hr = i32;
const Bstr = ?[*:0]u16;
const SafeArray = *opaque {};
const Variant = extern struct {
    vt: u16,
    reserved: [3]u16,
    data: extern union { text: Bstr, record: [2]?*anyopaque, number: f64 },
};
const automation_class = Guid.parse("{ff48dba4-60ef-4201-aa87-54103eef594e}");
const automation_iid = Guid.parse("{30cbe57d-d9d0-452a-ab13-7ac5ac4825ee}");
const invoke_iid = Guid.parse("{fb377fbe-8ea6-46d5-9c73-6499642d3059}");
const toggle_iid = Guid.parse("{94cf8058-9b8d-4ab9-8bfd-4cd0a33c8c70}");
const value_iid = Guid.parse("{a94cd8b1-0844-4cd6-9d2d-640537ab39e9}");
const wide = std.unicode.utf8ToUtf16LeStringLiteral;

extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) Hr;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "ole32" fn CoCreateInstance(*const Guid, ?Obj, u32, *const Guid, *?Obj) callconv(.winapi) Hr;
extern "oleaut32" fn SysFreeString(Bstr) callconv(.winapi) void;
extern "oleaut32" fn VariantClear(*Variant) callconv(.winapi) Hr;
extern "oleaut32" fn SafeArrayDestroy(*SafeArray) callconv(.winapi) Hr;
extern "oleaut32" fn SafeArrayGetLBound(*SafeArray, u32, *i32) callconv(.winapi) Hr;
extern "oleaut32" fn SafeArrayGetUBound(*SafeArray, u32, *i32) callconv(.winapi) Hr;
extern "oleaut32" fn SafeArrayGetElement(*SafeArray, *const i32, *i32) callconv(.winapi) Hr;
extern "user32" fn DestroyWindow(*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn Sleep(u32) callconv(.winapi) void;

fn method(comptime F: type, o: Obj, comptime index: usize) F {
    return @ptrCast(o.vtable[index]);
}

fn hr(result: Hr) !void {
    if (result >= 0) return;
    std.debug.print("UI Automation HRESULT 0x{x}\n", .{@as(u32, @bitCast(result))});
    return error.AutomationCallFailed;
}

fn release(o: Obj) void {
    _ = method(*const fn (Obj) callconv(.winapi) u32, o, 2)(o);
}

fn int(o: Obj, comptime slot: usize) !i32 {
    var result: i32 = undefined;
    try hr(method(*const fn (Obj, *i32) callconv(.winapi) Hr, o, slot)(o, &result));
    return result;
}

fn string(o: Obj, comptime slot: usize) ![]u8 {
    var bstr: Bstr = null;
    try hr(method(*const fn (Obj, *Bstr) callconv(.winapi) Hr, o, slot)(o, &bstr));
    defer SysFreeString(bstr);
    return std.unicode.utf16LeToUtf8Alloc(testing.allocator, if (bstr) |b| std.mem.span(b) else &.{});
}

fn expectString(o: Obj, comptime slot: usize, expected: []const u8) !void {
    const actual = try string(o, slot);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

fn pattern(o: Obj, id: i32, iid: *const Guid) !Obj {
    var out: ?Obj = null;
    try hr(method(*const fn (Obj, i32, *const Guid, *?Obj) callconv(.winapi) Hr, o, 14)(o, id, iid, &out));
    return out orelse error.MissingPattern;
}

fn action(o: Obj) !void {
    try hr(method(*const fn (Obj) callconv(.winapi) Hr, o, 3)(o));
}

fn namedChild(walker: Obj, parent: Obj, name: []const u8) !Obj {
    var child: ?Obj = null;
    const Navigate = *const fn (Obj, Obj, *?Obj) callconv(.winapi) Hr;
    try hr(method(Navigate, walker, 4)(walker, parent, &child));
    while (child) |next| {
        errdefer release(next);
        const actual = try string(next, 23); // CurrentName
        defer testing.allocator.free(actual);
        if (std.mem.eql(u8, actual, name)) return next;
        child = null;
        try hr(method(Navigate, walker, 6)(walker, next, &child));
        release(next);
    }
    return error.ElementNotFound;
}

fn runtimeId(o: Obj) ![]i32 {
    var result: ?*SafeArray = null;
    try hr(method(*const fn (Obj, *?*SafeArray) callconv(.winapi) Hr, o, 4)(o, &result));
    const array = result orelse return error.NoRuntimeId;
    defer _ = SafeArrayDestroy(array);
    var low: i32 = undefined;
    var high: i32 = undefined;
    try hr(SafeArrayGetLBound(array, 1, &low));
    try hr(SafeArrayGetUBound(array, 1, &high));
    try testing.expect(high >= low);
    const ids = try testing.allocator.alloc(i32, @intCast(high - low + 1));
    errdefer testing.allocator.free(ids);
    for (ids, 0..) |*id, i| {
        const index = low + @as(i32, @intCast(i));
        try hr(SafeArrayGetElement(array, &index, id));
    }
    return ids;
}

const ViewState = struct {
    thread: u32,
    clicks: usize = 0,
    checked: bool = false,
    enabled: bool = false,
    value: ui.EditBuffer,
    secret: ui.EditBuffer,
    modal: bool = false,

    fn view(s: *ViewState, c: *ui.Context) void {
        std.debug.assert(s.thread == std.os.windows.GetCurrentThreadId());
        const box = ui.div(c).sizeFull().column().itemsStart();
        defer box.end();
        if (s.clicks != 0) ui.text(c, "Inserted", .{}); // shifts the keyed elements' indices
        if (ui.button(c, "Act", .{}).clicked) s.clicks += 1;
        _ = ui.button(c, "Disabled", .{ .disabled = true });
        _ = ui.checkbox(c, "Check", &s.checked);
        _ = ui.toggle(c, "Switch", &s.enabled);
        _ = ui.textField(c, "Value", &s.value, .{});
        _ = ui.textField(c, "Password", &s.secret, .{ .password = true });
        if (ui.dialog(c, "test-modal", &s.modal, .{ .w = 220, .h = 140 })) |dialog| {
            defer dialog.end();
            dialog.setName("Settings dialog");
            if (ui.button(c, "Close dialog", .{}).clicked) dialog.dismiss();
        }
        const rows = ui.virtualList(c, "Rows", 100, 24, 60);
        defer rows.end();
        for (rows.first..rows.stop) |i| {
            c.keyInt(i);
            const row = ui.div(c).h(24);
            defer row.end();
            ui.textf(c, .{}, "Row {d}", .{i});
        }
    }
};

const Client = struct {
    hwnd: *anyopaque,
    phase: std.atomic.Value(enum(u32) { running, open_modal, modal_open, destroy, destroyed, done }) =
        .init(.running),
    result: anyerror!void = {},

    fn run(client: *Client) void {
        client.result = client.exercise();
        client.phase.store(.done, .release);
    }

    fn exercise(client: *Client) !void {
        try hr(CoInitializeEx(null, 0)); // COINIT_MULTITHREADED
        defer CoUninitialize();
        var out: ?Obj = null;
        try hr(CoCreateInstance(&automation_class, null, 1, &automation_iid, &out));
        const automation = out orelse return error.NoAutomationClient;
        defer release(automation);
        out = null;
        try hr(method(*const fn (Obj, *anyopaque, *?Obj) callconv(.winapi) Hr, automation, 6)(automation, client.hwnd, &out));
        const root = out orelse return error.NoRoot;
        defer release(root);
        try expectString(root, 40, "zigui"); // CurrentFrameworkId distinguishes the HWND proxy.
        out = null;
        try hr(method(*const fn (Obj, *?Obj) callconv(.winapi) Hr, automation, 16)(automation, &out));
        const walker = out orelse return error.NoWalker;
        defer release(walker);

        const button = try namedChild(walker, root, "Act");
        defer release(button);
        try testing.expectEqual(@as(i32, 50000), try int(button, 21));
        const before = try runtimeId(button);
        defer testing.allocator.free(before);
        const invoke = try pattern(button, 10000, &invoke_iid);
        defer release(invoke);
        try action(invoke);
        // Invoke is posted; wait for the real tree to have rebuilt before comparing ids.
        for (0..200) |i| {
            const inserted = namedChild(walker, root, "Inserted") catch |err| {
                if (err != error.ElementNotFound or i == 199) return err;
                Sleep(5);
                continue;
            };
            release(inserted);
            break;
        }
        const button_again = try namedChild(walker, root, "Act");
        defer release(button_again);
        const after = try runtimeId(button_again);
        defer testing.allocator.free(after);
        try testing.expectEqualSlices(i32, before, after);

        const disabled = try namedChild(walker, root, "Disabled");
        defer release(disabled);
        try testing.expectEqual(@as(i32, 0), try int(disabled, 28));
        const disabled_invoke = try pattern(disabled, 10000, &invoke_iid);
        defer release(disabled_invoke);
        try testing.expectEqual(@as(Hr, @bitCast(@as(u32, 0x80040200))), method(*const fn (Obj) callconv(.winapi) Hr, disabled_invoke, 3)(disabled_invoke));

        for ([_][]const u8{ "Check", "Switch" }) |label| {
            const check = try namedChild(walker, root, label);
            defer release(check);
            try testing.expectEqual(@as(i32, 50002), try int(check, 21));
            const toggle = try pattern(check, 10015, &toggle_iid);
            defer release(toggle);
            try testing.expectEqual(@as(i32, 0), try int(toggle, 4));
            try action(toggle);
            try testing.expectEqual(@as(i32, 1), try int(toggle, 4));
        }

        const field = try namedChild(walker, root, "Value");
        defer release(field);
        try testing.expectEqual(@as(i32, 50004), try int(field, 21));
        const value = try pattern(field, 10002, &value_iid);
        defer release(value);
        try testing.expectEqual(@as(i32, 0), try int(value, 5));
        try expectString(value, 4, "original");
        const set = method(*const fn (Obj, [*:0]const u16) callconv(.winapi) Hr, value, 3);
        try hr(set(value, wide("")));
        try expectString(value, 4, "");
        try hr(set(value, wide("新 😀")));
        try expectString(value, 4, "新 😀");

        const protected = try namedChild(walker, root, "Password");
        defer release(protected);
        try testing.expectEqual(@as(i32, 50004), try int(protected, 21));
        try testing.expect((try int(protected, 35)) != 0); // CurrentIsPassword
        var raw: Variant = undefined;
        try hr(method(*const fn (Obj, i32, *Variant) callconv(.winapi) Hr, protected, 10)(protected, 30045, &raw));
        defer _ = VariantClear(&raw);
        if (raw.vt == 8) try testing.expect(raw.data.text == null or raw.data.text.?[0] == 0);
        out = null;
        _ = method(*const fn (Obj, i32, *const Guid, *?Obj) callconv(.winapi) Hr, protected, 14)(protected, 10002, &value_iid, &out);
        if (out) |unexpected| {
            release(unexpected);
            return error.PasswordExposedValuePattern;
        }

        const list = try namedChild(walker, root, "Rows");
        defer release(list);
        try testing.expectEqual(@as(i32, 50008), try int(list, 21));
        const row = try namedChild(walker, list, "Row 0");
        defer release(row);
        try testing.expectEqual(@as(i32, 50007), try int(row, 21));

        const background = try namedChild(walker, root, "Check");
        defer release(background);
        const background_toggle = try pattern(background, 10015, &toggle_iid);
        defer release(background_toggle);

        client.phase.store(.open_modal, .release);
        while (client.phase.load(.acquire) != .modal_open) Sleep(1);
        const dialog = try namedChild(walker, root, "Settings dialog");
        defer release(dialog);
        try testing.expectError(error.ElementNotFound, namedChild(walker, root, "Act"));
        const invoke_result = method(*const fn (Obj) callconv(.winapi) Hr, invoke, 3)(invoke);
        // UIAutomationCore may translate the provider's HRESULT for a stale pattern.
        // Reject each action and verify the backing state on the UI thread below.
        try testing.expect(invoke_result < 0);
        try testing.expect(set(value, wide("background edit")) < 0);
        const toggle_result = method(*const fn (Obj) callconv(.winapi) Hr, background_toggle, 3)(
            background_toggle,
        );
        try testing.expect(toggle_result < 0);
        const close = try namedChild(walker, dialog, "Close dialog");
        defer release(close);
        const close_invoke = try pattern(close, 10000, &invoke_iid);
        defer release(close_invoke);
        try action(close_invoke);
        for (0..200) |i| {
            const restored = namedChild(walker, root, "Act") catch |err| {
                if (err != error.ElementNotFound or i == 199) return err;
                Sleep(5);
                continue;
            };
            release(restored);
            break;
        }

        client.phase.store(.destroy, .release);
        while (client.phase.load(.acquire) != .destroyed) Sleep(1);
        var state: i32 = undefined;
        const stale = method(*const fn (Obj, *i32) callconv(.winapi) Hr, button, 21)(button, &state);
        try testing.expectEqual(@as(Hr, @bitCast(@as(u32, 0x80040201))), stale);
    }
};

test "UIA client enumerates and operates a hidden window, then observes its destruction" {
    var fake = try ui.FakeText.init(testing.allocator);
    defer fake.deinit();
    var state: ViewState = .{
        .thread = std.os.windows.GetCurrentThreadId(),
        .value = ui.EditBuffer.init(testing.allocator),
        .secret = ui.EditBuffer.init(testing.allocator),
    };
    defer state.value.deinit();
    defer state.secret.deinit();
    try state.value.setText("original");
    try state.secret.setText("never expose this secret");
    var window: ui.platform.Window = undefined;
    try window.init(testing.allocator, fake.system(), ui.View.init(&state, ViewState.view), .{
        .size = .{ .w = 320, .h = 400 },
        .visible = false,
        .gpu = null,
    });
    var open = true;
    defer if (open) window.deinit();
    window.frame();
    var client: Client = .{ .hwnd = window.hwnd };
    const worker = try std.Thread.spawn(.{}, Client.run, .{&client});
    while (true) {
        switch (client.phase.load(.acquire)) {
            .done => break,
            .destroy => {
                // Destroy the actual HWND, then release the Zig window while the client
                // still holds elements and patterns from it.
                const destroyed = DestroyWindow(window.hwnd);
                window.deinit();
                open = false;
                client.phase.store(.destroyed, .release);
                std.debug.assert(destroyed != 0);
            },
            .destroyed => {},
            .open_modal => {
                state.modal = true;
                window.frame();
                client.phase.store(.modal_open, .release);
            },
            .running, .modal_open => window.pump(),
        }
        Sleep(1);
    }
    worker.join();
    try client.result;
    try testing.expectEqual(@as(usize, 1), state.clicks);
    try testing.expect(state.checked and state.enabled);
    try testing.expectEqualStrings("新 😀", state.value.text());
    try testing.expectEqualStrings("never expose this secret", state.secret.text());
}
