//! Windows app appearance and display-language defaults.
const utf16 = @import("std").unicode.utf8ToUtf16LeStringLiteral;
const Locale = @import("autocode_i18n").Locale;
extern "kernel32" fn GetUserDefaultUILanguage() callconv(.winapi) u16;

/// Simplified Chinese display languages select Chinese; everything else falls back to English.
pub fn displayLocale() Locale {
    return switch (GetUserDefaultUILanguage()) {
        0x0004, 0x0804, 0x1004 => .zh_cn,
        else => .en,
    };
}

extern "advapi32" fn RegGetValueW(
    usize,
    [*:0]const u16,
    [*:0]const u16,
    u32,
    ?*u32,
    *u32,
    *u32,
) callconv(.winapi) i32;

/// Missing or unreadable personalization settings leave the default appearance unchanged.
pub fn prefersDark() bool {
    const key = utf16("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize");
    const hkcu: usize = @bitCast(@as(isize, -2147483647));
    const rrf_rt_reg_dword = 0x00000010;
    var light: u32 = 1;
    var size: u32 = @sizeOf(u32);
    const status = RegGetValueW(
        hkcu,
        key,
        utf16("AppsUseLightTheme"),
        rrf_rt_reg_dword,
        null,
        &light,
        &size,
    );
    return status == 0 and size == @sizeOf(u32) and light == 0;
}
