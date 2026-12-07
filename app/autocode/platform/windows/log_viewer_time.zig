//! Display conversion only: log records and exported text keep their UTC timestamps.
const std = @import("std");
const w = std.os.windows;

const SystemTime = extern struct {
    year: u16,
    month: u16,
    day_of_week: u16,
    day: u16,
    hour: u16,
    minute: u16,
    second: u16,
    milliseconds: u16,
};

/// Use the configured Windows time zone and the rules in effect at the event's instant.
pub fn localSeconds(ts_ms: i64) ?u32 {
    const ticks = std.math.cast(u64, (@as(i128, ts_ms) - std.time.epoch.windows * std.time.ms_per_s) * 10_000) orelse return null;
    const file: w.FILETIME = .{ .dwLowDateTime = @truncate(ticks), .dwHighDateTime = @truncate(ticks >> 32) };
    var utc: SystemTime = undefined;
    if (!FileTimeToSystemTime(&file, &utc).toBool()) return null;
    var local: SystemTime = undefined;
    if (!SystemTimeToTzSpecificLocalTimeEx(null, &utc, &local).toBool()) return null;
    return @as(u32, local.hour) * 3600 + @as(u32, local.minute) * 60 + local.second;
}

extern "kernel32" fn FileTimeToSystemTime(*const w.FILETIME, *SystemTime) callconv(.winapi) w.BOOL;
extern "kernel32" fn SystemTimeToTzSpecificLocalTimeEx(?*const anyopaque, *const SystemTime, *SystemTime) callconv(.winapi) w.BOOL;
