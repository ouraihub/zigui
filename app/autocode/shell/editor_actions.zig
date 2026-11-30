//! Requests and presents same-document code actions without executing server commands.
const std = @import("std");
const ui = @import("zigui_ui");
const Language = @import("autocode_language_contract").State;
const Locale = @import("autocode_i18n").Locale;

pub const State = struct {
    request: ?Language.AssistRequest = null,
    open: bool = false,
    selection: ?ui.EditRange = null,

    pub fn draw(self: *State, c: *ui.Context, locale: Locale, field: ui.TextFieldResponse, buffer: *const ui.EditBuffer, language: *Language) void {
        if (language.status != .ready or field.revision != buffer.revision or field.composing or !c.window_active) {
            self.* = .{};
            return;
        }
        if (field.selection) |selection| self.selection = selection;
        const r = self.selection orelse return;
        const text = buffer.text();
        if (r.start > text.len or r.end > text.len) return;
        const label = if (locale == .zh_cn) "代码操作" else "Code actions";
        c.key("code-action-anchor");
        const anchor = ui.div(c).itemsStart();
        defer anchor.end();
        const trigger = ui.button(c, label, .{ .key = "code-action-request" });
        if (trigger.clicked) {
            const request: Language.AssistRequest = .{
                .kind = .actions,
                .position = point(text, @min(r.start, r.end)),
                .end = point(text, @max(r.start, r.end)),
                .revision = buffer.revision,
                .token = c.frame_no,
            };
            self.request = request;
            self.open = true;
            language.assist_request = request;
        }
        const request = self.request orelse return;
        if (request.revision != buffer.revision) self.open = false;
        const menu = ui.menu(c, "toolbar-actions", &self.open, anchor.id(), .{ .w = 360, .h = 180 }) orelse return;
        defer menu.end();
        menu.setName(label);
        const result = language.assist_result orelse {
            ui.text(c, if (locale == .zh_cn) "正在请求代码操作…" else "Requesting code actions…", .{});
            return;
        };
        if (!std.meta.eql(result.request, request)) return;
        if (result.actions.len == 0) {
            ui.text(c, if (locale == .zh_cn) "没有可应用的代码操作" else "No applicable code actions", .{});
            return;
        }
        const list = ui.scrollArea(c, "code-action-items", 160);
        defer list.end();
        for (result.actions, 0..) |action, i| {
            c.keyInt(i);
            const name = c.alloc().dupe(u8, action.title) catch @panic("out of memory");
            if (ui.button(c, name, .{}).clicked) {
                language.apply_action = .{ .request = request, .index = i };
                menu.dismiss();
            }
        }
    }
};

fn point(text: []const u8, at: usize) Language.Position {
    const before = text[0..at];
    const start = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |i| i + 1 else 0;
    return .{ .line = @intCast(std.mem.count(u8, before, "\n")), .character = @intCast(std.unicode.calcUtf16LeLen(before[start..]) catch 0) };
}
