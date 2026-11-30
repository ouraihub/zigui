//! Hover and signature popovers bound to a committed editor revision.
const std = @import("std");
const ui = @import("zigui_ui");
const E = @import("autocode_settings_contract").editor;
const Language = @import("autocode_language_contract").State;
const Locale = @import("autocode_i18n").Locale;

pub const State = struct {
    hover_at: ?usize = null,
    hover_since: u64 = 0,
    hiding_at: ?u64 = null,
    hover_request: ?Language.AssistRequest = null,
    signature_request: ?Language.AssistRequest = null,
    pointer: ui.Point = .{},
    tip: ui.Rect = .{},

    pub fn draw(self: *State, c: *ui.Context, locale: Locale, field: ui.TextFieldResponse, buffer: *const ui.EditBuffer, prefs: *const E.Settings, lsp: *Language, accepted_at: ?usize) void {
        if (lsp.status != .ready or field.composing or !c.window_active or c.input.keyPressed(.escape, .{})) {
            self.* = .{};
            return;
        }
        if (field.revision != buffer.revision and accepted_at == null) return;
        const text = buffer.text();
        const now = c.time_ms;
        if (field.selection) |selection| {
            const caret = accepted_at orelse selection.end;
            const typed = c.input.text();
            const paired = field.changed and typed.len == 1 and caret < text.len and switch (typed[0]) {
                '(' => text[caret] == ')',
                '[' => text[caret] == ']',
                '{' => text[caret] == '}',
                else => false,
            };
            const trigger = (prefs.flag(.auto_signature_help, null) and field.changed and typed.len != 0 and
                std.mem.indexOfAny(u8, typed, "(,") != null) or
                (prefs.flag(.show_signature_help_after_edits, null) and (paired or accepted_at != null));
            if (trigger and selection.start == selection.end and caret <= text.len and lsp.assist_request == null) {
                const request: Language.AssistRequest = .{ .kind = .signature, .position = position(text, caret), .revision = buffer.revision, .token = c.frame_no };
                self.signature_request = request;
                lsp.assist_request = request;
            }
            if (self.signature_request) |request| {
                if (request.revision == buffer.revision and std.meta.eql(request.position, position(text, caret))) {
                    if (response(lsp, request)) |label| if (c.ime_caret) |anchor| {
                        if (anchor.owner == field.id) if (c.rectOf(field.id)) |rect| {
                            _ = popup(c, title(locale, "Signature help", "签名帮助"), label, .{
                                .x = rect.x + anchor.rect.x,
                                .y = rect.y + anchor.rect.y + anchor.rect.h,
                            });
                            return;
                        };
                    };
                    // Do not let a delayed hover request cancel a signature reply in flight.
                    if (lsp.assist_result == null or !std.meta.eql(lsp.assist_result.?.request, request)) return;
                    self.signature_request = null;
                } else self.signature_request = null;
            }
        } else self.signature_request = null;

        if (!prefs.flag(.hover_popover_enabled, null) or c.completion_owner == field.id or c.input.pointer_down) {
            self.hover_at = null;
            self.hover_request = null;
            self.tip = .{};
            return;
        }
        const inside = prefs.flag(.hover_popover_sticky, null) and self.tip.contains(c.input.pointer) and self.hover_request != null;
        const at = if (inside) self.hover_at else field.hover_offset;
        if (at == null) {
            const request = self.hover_request orelse return;
            const label = if (request.revision == field.revision) response(lsp, request) else null;
            const delay: u64 = @intFromFloat(prefs.number(.hover_popover_hiding_delay, null));
            const deadline = self.hiding_at orelse now +| delay;
            self.hiding_at = deadline;
            if (label != null and now < deadline) {
                wake(c, deadline - now);
                self.tip = popup(c, title(locale, "Hover information", "悬停提示"), label.?, self.pointer);
                return;
            }
            self.hover_at = null;
            self.hover_request = null;
            self.tip = .{};
            return;
        }
        self.hiding_at = null;
        if (self.hover_at != at or (self.hover_request != null and self.hover_request.?.revision != field.revision)) {
            self.hover_at = at;
            self.hover_since = now;
            self.hover_request = null;
            self.pointer = .{ .x = c.input.pointer.x, .y = c.input.pointer.y + 14 };
            self.tip = .{};
        }
        const delay: u64 = @intFromFloat(prefs.number(.hover_popover_delay, null));
        if (now -| self.hover_since < delay) {
            wake(c, delay - (now -| self.hover_since));
            return;
        }
        if (self.hover_request == null and lsp.assist_request == null and at.? <= text.len) {
            const request = makeRequest(.hover, field, text, at.?, c.frame_no);
            self.hover_request = request;
            lsp.assist_request = request;
        }
        if (self.hover_request) |request| if (response(lsp, request)) |label| {
            self.tip = popup(c, title(locale, "Hover information", "悬停提示"), label, self.pointer);
        };
    }
};

fn makeRequest(kind: Language.AssistKind, field: ui.TextFieldResponse, text: []const u8, at: usize, frame: u64) Language.AssistRequest {
    return .{ .kind = kind, .position = position(text, at), .revision = field.revision, .token = frame };
}

fn position(text: []const u8, offset: usize) Language.Position {
    const prefix = text[0..@min(text.len, offset)];
    const start = if (std.mem.lastIndexOfScalar(u8, prefix, '\n')) |i| i + 1 else 0;
    return .{ .line = @intCast(std.mem.count(u8, prefix, "\n")), .character = @intCast(std.unicode.calcUtf16LeLen(prefix[start..]) catch 0) };
}

fn response(lsp: *const Language, request: Language.AssistRequest) ?[]const u8 {
    const result = lsp.assist_result orelse return null;
    return if (std.meta.eql(result.request, request) and result.text.len != 0) result.text else null;
}

fn wake(c: *ui.Context, delta: u64) void {
    const delay: u32 = @intCast(@min(delta, std.math.maxInt(u32)));
    c.frame_after_ms = @min(c.frame_after_ms orelse delay, delay);
}

fn title(locale: Locale, en: []const u8, zh: []const u8) []const u8 {
    return if (locale == .zh_cn) zh else en;
}

fn popup(c: *ui.Context, name: []const u8, text: []const u8, at: ui.Point) ui.Rect {
    const gap = c.theme.controls.gap;
    const width = @min(c.size.w, 480);
    const rows = c.text.wrap(c.alloc(), text, .{ .size = c.theme.font_size, .wrap = true }, @max(1, width - 2 * gap)) catch @panic("out of memory");
    const height = @min(c.size.h, c.text.lineHeight(.{ .size = c.theme.font_size }) * @as(f32, @floatFromInt(@max(1, rows.len))) + 2 * gap);
    const x = std.math.clamp(at.x, 0, @max(0, c.size.w - width));
    const y = std.math.clamp(if (at.y + height <= c.size.h) at.y else at.y - height - 14, 0, @max(0, c.size.h - height));
    c.key(name);
    const box = ui.windowOverlay(c, .{ .x = x, .y = y }, .{ .w = width, .h = height });
    defer box.end();
    _ = box.p(gap).bg(c.theme.surface).border(c.theme.border, c.theme.controls.stroke).rounded(c.theme.radius).clip();
    _ = box.interact(.{ .name = name, .focusable = false, .preserve_focus = true });
    ui.text(c, c.alloc().dupe(u8, text) catch @panic("out of memory"), .{ .wrap = true });
    return .{ .x = x, .y = y, .w = width, .h = height };
}

test "hover waits for the configured delay and rejects a stale response" {
    const t = std.testing;
    const Scene = struct {
        buffer: ui.EditBuffer,
        popup_state: State = .{},
        lsp: Language = .{ .status = .ready },
        prefs: E.Settings = .{},
        fn draw(scene: *@This(), c: *ui.Context) void {
            scene.popup_state.draw(c, .en, .{ .id = 1, .hover_offset = 5, .revision = scene.buffer.revision }, &scene.buffer, &scene.prefs, &scene.lsp, null);
        }
    };
    var scene: Scene = .{ .buffer = .init(t.allocator) };
    defer scene.buffer.deinit();
    try scene.buffer.setText("😀 name");
    scene.prefs.global[@backingInt(E.Id.hover_popover_delay)] = .{ .number = 30 };
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    const view = ui.View.init(&scene, Scene.draw);
    tester.frame(view);
    try t.expect(scene.lsp.assist_request == null);
    tester.ctx.time_ms += 30;
    tester.frame(view);
    const request = scene.lsp.assist_request.?;
    try t.expectEqual(@as(u32, 3), request.position.character);
    scene.lsp.assist_request = null;
    scene.lsp.assist_result = .{ .request = request, .text = "const name: String" };
    tester.frame(view);
    try t.expect(tester.has("Hover information"));
    try scene.buffer.setText("😀 renamed");
    tester.frame(view);
    try t.expect(!tester.has("Hover information"));
}

test "signature requests use the post-edit UTF-16 caret" {
    const t = std.testing;
    var buffer: ui.EditBuffer = .init(t.allocator);
    defer buffer.deinit();
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    for ([_][]const u8{ "😀f(", "😀f(x,", "😀f()", "😀function" }, 0..) |text, i| {
        try buffer.setText(text);
        var lsp: Language = .{ .status = .ready };
        var state: State = .{};
        var prefs: E.Settings = .{};
        prefs.global[@backingInt(E.Id.auto_signature_help)] = .{ .flag = i < 2 };
        prefs.global[@backingInt(E.Id.show_signature_help_after_edits)] = .{ .flag = i >= 2 };
        const caret = text.len - @as(usize, if (i == 2) 1 else 0);
        if (i < 3) tester.ctx.input.pushText(if (i == 1) "," else "(");
        state.draw(&tester.ctx, .en, .{
            .selection = .{ .start = caret, .end = caret },
            .revision = buffer.revision - @as(u64, if (i == 3) 1 else 0),
            .changed = i < 3,
        }, &buffer, &prefs, &lsp, if (i == 3) caret else null);
        const request = lsp.assist_request orelse return error.ExpectedSignatureRequest;
        try t.expectEqual(Language.AssistKind.signature, request.kind);
        try t.expectEqual(buffer.revision, request.revision);
        try t.expectEqual(@as(u32, @intCast(caret - 2)), request.position.character);
        tester.ctx.input.clearEvents();
    }
}
