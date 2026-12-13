//! UTC calendar formatting for local Git metadata.
const std = @import("std");
const epoch = std.time.epoch;
const Locale = @import("autocode_i18n").Locale;
const Format = @import("autocode_settings_contract").editor.version_control.GraphDateFormat;
const tr = @import("../settings/settings_content.zig").localized;
const first_supported_second = -62135596800; // 0001-01-01 UTC, proleptic Gregorian.
pub fn label(a: std.mem.Allocator, locale: Locale, timestamp: i64, format: Format) []const u8 {
    if (timestamp < first_supported_second or timestamp >= 253402300800) return tr(locale, "Unknown date", "未知日期");
    // Skip Gregorian cycles so formatting even the extreme dates takes under 400 iterations.
    const cycle_seconds: i64 = 146097 * 86400;
    const cycles = @divFloor(timestamp, cycle_seconds);
    const sec: epoch.EpochSeconds = .{ .secs = @intCast(@mod(timestamp, cycle_seconds)) };
    const year_day = sec.getEpochDay().calculateYearDay();
    const date = year_day.calculateMonthDay();
    const day = @as(u6, date.day_index) + 1;
    const year: u16 = @intCast(@as(i64, year_day.year) + 400 * cycles);
    const time = sec.getDaySeconds();
    const hour = time.getHoursIntoDay();
    const minute = time.getMinutesIntoHour();
    const month = date.month.numeric();
    const names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    return switch (format) {
        .default => if (locale == .zh_cn)
            a.print("{d:0>4}年{d}月{d}日 {d:0>2}:{d:0>2}", .{ year, month, day, hour, minute }) catch @panic("Git date")
        else
            a.print("{d:0>2} {s} {d:0>4} {d:0>2}:{d:0>2}", .{ day, names[month - 1], year, hour, minute }) catch @panic("Git date"),
        .iso => a.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{ year, month, day, hour, minute, time.getSecondsIntoMinute() }) catch @panic("Git date"),
    };
}

pub fn relative(a: std.mem.Allocator, locale: Locale, timestamp: i64, now: i64) []const u8 {
    if (timestamp > now or now == 0 or timestamp < first_supported_second) return label(a, locale, timestamp, .default);
    const age = now -| timestamp;
    if (age < 60) return tr(locale, "Just now", "刚刚");
    const units = [_]struct { seconds: i64, singular: []const u8, plural: []const u8, zh: []const u8 }{
        .{ .seconds = 604800, .singular = "week", .plural = "weeks", .zh = "周" },
        .{ .seconds = 86400, .singular = "day", .plural = "days", .zh = "天" },
        .{ .seconds = 3600, .singular = "hour", .plural = "hours", .zh = "小时" },
        .{ .seconds = 60, .singular = "minute", .plural = "minutes", .zh = "分钟" },
    };
    if (age >= 5 * 604800) return label(a, locale, timestamp, .default);
    for (units) |unit| {
        const count = @divTrunc(age, unit.seconds);
        if (count == 0) continue;
        return (if (locale == .zh_cn)
            a.print("{d} {s}前", .{ count, unit.zh })
        else
            a.print("{d} {s} ago", .{ count, if (count == 1) unit.singular else unit.plural })) catch @panic("Git relative date");
    }
    unreachable;
}

test "Git dates use UTC and support both display formats" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("31 Dec 1969 23:59", label(a, .en, -1, .default));
    try std.testing.expectEqualStrings("2000-02-29 12:34:56", label(a, .en, 951827696, .iso));
    try std.testing.expectEqualStrings("0001-01-01 00:00:00", label(a, .en, first_supported_second, .iso));
    try std.testing.expectEqualStrings("Unknown date", label(a, .en, first_supported_second - 1, .iso));
    try std.testing.expectEqualStrings("Unknown date", label(a, .en, std.math.maxInt(i64), .iso));
}
