//! Readable or compact views of the same redacted DAP metadata.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const trace = @import("autocode_debugger_trace");
const tr = @import("settings_content.zig").localized;

pub const State = struct {
    open: bool = false,
    enabled: bool = false,
    formatted: bool = true,
    count: usize = 0,
    entries: [trace.capacity]trace.Entry = undefined,

    pub fn draw(self: *State, c: *ui.Context, locale: Locale) void {
        if (!self.enabled) return;
        const title = tr(locale, "DAP Communications", "DAP 通信");
        if (ui.button(c, title, .{ .key = "dap-communications", .selected = self.open, .variant = .ghost }).clicked) self.open = !self.open;
        if (!self.open) return;
        ui.text(c, tr(locale, "Protocol metadata only; payloads are omitted.", "仅显示协议元数据，不记录消息载荷。"), .{ .wrap = true, .color = c.theme.muted });
        if (self.count == 0) return ui.text(c, tr(locale, "No DAP messages yet.", "暂无 DAP 消息。"), .{ .wrap = true });
        const line = c.text.lineHeight(.{ .size = c.theme.font_size, .mono = true }) + 4;
        const list = ui.virtualList(c, "dap-trace", self.count, line, @min(8 * line, line * @as(f32, @floatFromInt(self.count))));
        defer list.end();
        for (list.first..list.stop) |index| {
            c.keyInt(index);
            const row = ui.div(c).wFull().h(line).shrink(0).justifyCenter().clip();
            defer row.end();
            const text = label(c.alloc(), self.entries[self.count - 1 - index], self.formatted, locale) catch continue;
            ui.text(c, text, .{ .mono = !self.formatted, .truncate = true });
        }
    }
};

fn label(a: std.mem.Allocator, entry: trace.Entry, formatted: bool, locale: Locale) ![]const u8 {
    if (!formatted) return std.json.Stringify.valueAlloc(a, entry, .{ .emit_null_optional_fields = false });
    const direction = if (entry.direction == .sent) tr(locale, "Sent", "发送") else tr(locale, "Received", "接收");
    const status: []const u8 = if (entry.success) |ok| (if (ok) tr(locale, " · OK", " · 成功") else tr(locale, " · Failed", " · 失败")) else "";
    const seq = if (entry.seq) |n| try a.print(" #{d}", .{n}) else "";
    defer if (entry.seq != null) a.free(seq);
    return a.print("{s} {s}: {s}{s} ({d} B){s}", .{ direction, @tagName(entry.kind), @tagName(entry.name), seq, entry.bytes, status });
}

test "debugger trace presents readable or compact metadata" {
    const t = std.testing;
    const entry: trace.Entry = .{ .direction = .received, .kind = .response, .name = .next, .seq = 5, .bytes = 54, .success = false };
    const formatted = try label(t.allocator, entry, true, .en);
    defer t.allocator.free(formatted);
    try t.expectEqualStrings("Received response: next #5 (54 B) · Failed", formatted);
    const compact = try label(t.allocator, entry, false, .en);
    defer t.allocator.free(compact);
    try t.expectEqualStrings("{\"direction\":\"received\",\"kind\":\"response\",\"name\":\"next\",\"seq\":5,\"bytes\":54,\"success\":false}", compact);
}
