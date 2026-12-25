//! The OS owns capture and recognition. Only an explicit toolbar click invokes Win+H.
const Input = extern struct {
    kind: u32 = 1, // INPUT_KEYBOARD
    data: extern union {
        keyboard: extern struct {
            vk: u16,
            scan: u16 = 0,
            flags: u32 = 0,
            time: u32 = 0,
            extra: usize = 0,
        },
        mouse: extern struct {
            x: i32,
            y: i32,
            data: u32,
            flags: u32,
            time: u32,
            extra: usize,
        },
    },
};
const win: u16 = 0x5b;
const h: u16 = 0x48;

pub fn open(hwnd: *const anyopaque) bool {
    if (GetForegroundWindow() != hwnd or GetFocus() != hwnd) return false;
    for ([_]i32{ 0x10, 0x11, 0x12, win, 0x5c, h }) |vk| {
        if (GetAsyncKeyState(vk) < 0) return false;
    }
    const chord = [_]Input{ key(win, false), key(h, false), key(h, true), key(win, true) };
    const count = SendInput(chord.len, &chord, @sizeOf(Input));
    if (count == chord.len) return true;
    if (count != 0) {
        const release = [_]Input{ key(h, true), key(win, true) };
        _ = SendInput(release.len, &release, @sizeOf(Input));
    }
    return false;
}

fn key(vk: u16, up: bool) Input {
    return .{ .data = .{ .keyboard = .{ .vk = vk, .flags = if (up) 2 else 0 } } };
}

comptime {
    if (@sizeOf(Input) != (if (@sizeOf(usize) == 8) 40 else 28)) @compileError("unexpected Win32 INPUT layout");
}

extern "user32" fn GetForegroundWindow() callconv(.winapi) ?*const anyopaque;
extern "user32" fn GetFocus() callconv(.winapi) ?*const anyopaque;
extern "user32" fn GetAsyncKeyState(i32) callconv(.winapi) i16;
extern "user32" fn SendInput(u32, [*]const Input, i32) callconv(.winapi) u32;
