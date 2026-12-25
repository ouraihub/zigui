//! IMM32 subset from the Windows SDK. Use on the window's creating thread.
const w = @import("../system/win32.zig");

pub const Himc = *opaque {};
pub const start = 0x010d;
pub const end = 0x010e;
pub const composition = 0x010f;
pub const set_context = 0x0281;
pub const notify = 0x0282;
pub const char = 0x0286;
pub const request = 0x0288;
pub const show_composition = 0x80000000;
pub const comp_str = 0x0008;
pub const cursor_pos = 0x0080;
pub const result_str = 0x0800;
pub const change_candidate = 0x0003;
pub const close_candidate = 0x0004;
pub const open_candidate = 0x0005;
pub const request_composition = 0x0001;
pub const request_candidate = 0x0002;
pub const force_position = 0x0020;
pub const exclude = 0x0080;
pub const notify_composition = 0x0015;
pub const cancel = 0x0004;

pub const CompositionForm = extern struct { style: u32, pos: w.POINT, area: w.RECT };
pub const CandidateForm = extern struct { index: u32, style: u32, pos: w.POINT, area: w.RECT };

/// Borrow the window's input context; pair with `ImmReleaseContext`.
pub extern "imm32" fn ImmGetContext(w.HWND) callconv(.winapi) ?Himc;
pub extern "imm32" fn ImmReleaseContext(w.HWND, Himc) callconv(.winapi) w.BOOL;
/// String buffers and lengths are in bytes, not UTF-16 units; null queries the length.
pub extern "imm32" fn ImmGetCompositionStringW(Himc, u32, ?[*]u16, u32) callconv(.winapi) i32;
pub extern "imm32" fn ImmSetCompositionWindow(
    Himc,
    *const CompositionForm,
) callconv(.winapi) w.BOOL;
pub extern "imm32" fn ImmSetCandidateWindow(Himc, *const CandidateForm) callconv(.winapi) w.BOOL;
pub extern "imm32" fn ImmNotifyIME(Himc, u32, u32, u32) callconv(.winapi) w.BOOL;
