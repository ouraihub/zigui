//! Bottom dock for a VT screen. The host owns the process and consumes input between frames.
const std = @import("std");
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const vt = @import("autocode_terminal_contract");
const grid = @import("terminal_grid.zig");

pub const TerminalPane = struct {
    pub const Status = enum { idle, starting, failed, running, exited };
    const Request = union(enum) { send: vt.Input, paste };
    status: Status = .idle,
    screen: vt.Screen = .{},
    size: vt.Size = .{},
    shell_name: []const u8 = "cmd.exe",
    font_size: ?f32 = null,
    font: ui.text_system.Font = .{},
    focus_input: bool = false,
    send_failed: bool = false,
    requests: [ui.input.max_keys + 1]Request = undefined,
    request_count: usize = 0,
    text_buffer: [8192]u8 = undefined,
    scroll: i32 = 0,

    /// Returns true when the user hides the dock. The shell keeps running.
    pub fn view(self: *TerminalPane, c: *ui.Context, locale: i18n.Locale, height: f32) bool {
        const th = c.theme;
        const style: ui.text_system.TextStyle = .{
            .size = self.font_size orelse th.font_size,
            .mono = true,
            .font = self.font,
        };
        const metrics: grid.Metrics = .{
            .cell_w = @max(1, c.text.width("M", style)),
            .cell_h = @max(1, c.text.lineHeight(style)),
            .pad = th.controls.gap,
        };
        const bar_height: f32 = 32;
        c.key("terminal-dock");
        const pane = ui.div(c).wFull().h(height).shrink(0).clip()
            .bg(th.content_background orelse th.background);
        defer pane.end();
        c.node(pane.index).name = locale.text(.terminal_pane);
        c.node(pane.index).semantic = .group;
        const width = if (c.rectOf(pane.id())) |rect| rect.w else c.size.w;
        c.node(pane.index).built_width = width;
        const screen_h = @max(0, height - bar_height - th.controls.stroke);
        self.size = metrics.size(width, screen_h);
        const hidden = blk: {
            const bar = ui.div(c).row().wFull().h(bar_height).px(th.controls.inset)
                .shrink(0).itemsCenter().gap(th.controls.inset)
                .bg(th.title_background orelse th.surface);
            defer bar.end();
            const tab = ui.div(c).row().itemsCenter().gap(th.controls.gap).px(th.controls.gap)
                .h(24).rounded(th.radius).bg(th.tab_selected_background orelse th.surface);
            ui.icon(c, .terminal, null);
            const title = if (self.status == .running or self.status == .exited)
                c.alloc().dupe(u8, self.shell_name) catch @panic("terminal title: out of memory")
            else
                locale.text(.terminal);
            ui.text(c, title, .{ .truncate = true });
            tab.end();
            if (self.send_failed)
                ui.text(c, locale.text(.terminal_send_failed), .{ .color = th.muted, .truncate = true });
            ui.spacer(c);
            break :blk ui.iconButton(c, "hide", locale.text(.close_terminal), .close, .{
                .size = 26,
            }).clicked;
        };
        ui.divider(c);
        if (self.status == .running or self.status == .exited)
            self.drawScreen(c, locale, style, metrics, hidden);
        if (self.status != .running) {
            const actions = ui.div(c).wFull().p(th.controls.gap).itemsStart().gap(th.controls.inset);
            defer actions.end();
            const message: i18n.Message = switch (self.status) {
                .idle, .starting => .terminal_starting,
                .failed => .terminal_start_failed,
                .exited => .terminal_closed,
                .running => unreachable,
            };
            ui.text(c, locale.text(message), .{ .color = th.muted, .wrap = true });
            if ((self.status == .failed or self.status == .exited) and
                ui.button(c, locale.text(.restart_terminal), .{ .key = "start" }).clicked)
            {
                self.status = .starting;
                self.focus_input = true;
            }
        }
        return hidden;
    }

    fn drawScreen(self: *TerminalPane, c: *ui.Context, locale: i18n.Locale, style: ui.text_system.TextStyle, metrics: grid.Metrics, hidden: bool) void {
        const running = self.status == .running and !hidden;
        c.key("terminal-screen");
        const box = ui.div(c).wFull().h(0).grow(1).clip();
        defer box.end();
        const hit = box.interact(.{ .name = locale.text(.terminal_screen), .focusable = running, .cursor = .text });
        c.node(box.index).semantic = .group;
        if (running) {
            c.keyboard_owner = hit.id;
            if (self.focus_input) {
                self.focus_input = false;
                c.setFocus(hit.id);
            }
            if (c.keyboard_target == hit.id and c.focus == hit.id) self.capture(c, hit.id);
        }
        if (c.input.wheel.y != 0 and hit.hovered and c.modal_scope == std.math.maxInt(u32)) {
            self.scroll += @intFromFloat(std.math.clamp(@round(-c.input.wheel.y / metrics.cell_h), -100, 100));
        }
        grid.draw(c, box.index, self.screen, style, metrics, running and c.focus == hit.id);
    }

    fn append(self: *TerminalPane, request: Request) void {
        if (self.request_count == self.requests.len) return;
        self.requests[self.request_count] = request;
        self.request_count += 1;
    }

    fn capture(self: *TerminalPane, c: *ui.Context, id: ui.Id) void {
        const text = c.input.text();
        if (text.len != 0) {
            if (text.len > self.text_buffer.len) {
                self.send_failed = true;
                c.changed = true;
            } else {
                @memcpy(self.text_buffer[0..text.len], text);
                self.append(.{ .send = .{ .text = self.text_buffer[0..text.len] } });
            }
        }
        if (c.preedit(id) != null or c.input.ime_commit != null) return;
        for (c.input.keys()) |event| {
            if (event.mods.super) continue;
            if ((event.key == .v and event.mods.ctrl and event.mods.shift and !event.mods.alt) or
                (event.key == .insert and event.mods == (ui.input.Mods{ .shift = true })))
            {
                self.append(.paste);
                continue;
            }
            if (event.key == .tab and event.mods.ctrl and !event.mods.alt) continue;
            const mods: vt.Mods = .{ .shift = event.mods.shift, .alt = event.mods.alt, .ctrl = event.mods.ctrl };
            if (std.meta.stringToEnum(vt.Key, @tagName(event.key))) |key| {
                self.append(.{ .send = .{ .key = .{ .value = key, .mods = mods } } });
            } else if (mods.ctrl or mods.alt) {
                const char = switch (event.key) {
                    .character => event.character,
                    .space => ' ',
                    .comma => ',',
                    else => if (@tagName(event.key).len == 1) @tagName(event.key)[0] else 0,
                };
                if (char != 0) self.append(.{ .send = .{ .character = .{ .value = char, .mods = mods } } });
            }
        }
    }
};

test "terminal sends text before Enter and owns Tab without a command textbox" {
    const t = std.testing;
    const View = struct {
        fn draw(pane: *TerminalPane, c: *ui.Context) void {
            _ = pane.view(c, .en, 280);
        }
    };
    var pane: TerminalPane = .{ .status = .running, .focus_input = true };
    const cells = [_]vt.Cell{
        .{ .chars = .{ '>', 0, 0, 0, 0, 0 }, .fg = @fromBackingInt(@as(u32, 0x40cc80)) },
        .{},
    };
    pane.screen = .{ .size = .{ .cols = 2, .rows = 1 }, .cells = &cells, .cursor = .{ .col = 1 } };
    pane.font = .{ .family = "Consolas", .fallbacks = &.{"Segoe UI Symbol"} };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 600, .h = 300 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&pane, View.draw));
    const control = try tester.node("Terminal screen");
    try t.expectEqual(control.id, tester.ctx.focus);
    try t.expect(tester.ctx.ime_caret.?.rect.x > control.rect.x);
    var glyph_seen = false;
    for (tester.ctx.nodes.items) |node| {
        if (node.content != .canvas) continue;
        for (node.content.canvas.shapes.items) |shape| {
            if (shape != .text or !std.mem.eql(u8, shape.text.str, ">")) continue;
            try t.expectEqual(ui.Color.hex(0x40cc80), shape.text.color);
            try t.expectEqualStrings("Consolas", shape.text.style.font.family.?);
            glyph_seen = true;
        }
    }
    try t.expect(glyph_seen);
    try t.expect(!tester.has("Run command"));
    tester.typeText("echo 中");
    try t.expectEqual(@as(usize, 1), pane.request_count);
    try t.expectEqualStrings("echo 中", pane.requests[0].send.text);
    tester.key(.tab, .{});
    try t.expectEqual(control.id, tester.ctx.focus);
    try t.expectEqual(vt.Key.tab, pane.requests[1].send.key.value);
    tester.key(.enter, .{});
    try t.expectEqual(vt.Key.enter, pane.requests[2].send.key.value);
    tester.key(.tab, .{ .ctrl = true });
    try t.expect(tester.ctx.focus != control.id);
    try t.expectEqual(@as(usize, 3), pane.request_count);
}
