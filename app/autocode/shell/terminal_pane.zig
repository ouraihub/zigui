//! Dock for a VT screen. The host owns the process and consumes input between frames.
const std = @import("std");
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const vt = @import("autocode_terminal_contract");
const grid = @import("terminal_grid.zig");
const Terminal = @import("autocode_settings_contract").Terminal;
const screen_text = @import("terminal_screen_text.zig");

const Viewport = struct {
    size: vt.Size = .{},
    history: u32 = 0,
    offset: u32 = 0,
    alternate: bool = false,
};
const link_capacity = vt.max_cols;
const blink_half_period_ms = 500;
const MouseButtons = packed struct(u3) { left: bool = false, middle: bool = false, right: bool = false };

pub const TerminalPane = struct {
    pub const Status = enum { idle, starting, failed, running, exited, restricted };
    const Request = union(enum) { send: vt.Input, paste };
    status: Status = .idle,
    screen: vt.Screen = .{},
    size: vt.Size = .{},
    shell_name: []const u8 = "cmd.exe",
    prefs: Terminal = .{},
    system_auto_hide_scrollbars: bool = true,
    accessible_mode: bool = false,
    font: ui.text_system.Font = .{},
    focus_input: bool = false,
    send_failed: bool = false,
    requests: [ui.input.max_keys + 8]Request = undefined,
    request_count: usize = 0,
    text_buffer: [8192]u8 = undefined,
    scroll: i32 = 0,
    /// Pane-owned until consumed by the host after this frame.
    link: ?[]const u8 = null,
    link_buffer: [link_capacity]u8 = undefined,
    link_press: ?struct { index: usize, len: usize } = null,
    wheel_fraction: ui.Point = .{},
    report_wheel_fraction: ui.Point = .{},
    selection: ?grid.Selection = null,
    selection_drag: ?usize = null,
    viewport: Viewport = .{},
    reported_buttons: MouseButtons = .{},
    last_mouse_cell: ?usize = null,
    reported_mouse_cell: usize = 0,
    thumb_grab: ?f32 = null,
    blink_epoch: u64 = 0,
    blink_cursor: ?vt.Cursor = null,

    pub fn resetInteraction(self: *TerminalPane) void {
        self.selection = null;
        self.selection_drag = null;
        self.link_press = null;
        self.wheel_fraction = .{};
        self.report_wheel_fraction = .{};
        if (self.status == .running) self.releaseMouse(self.reported_mouse_cell, .{}, .{});
        self.reported_buttons = .{};
        self.last_mouse_cell = null;
        self.thumb_grab = null;
        self.blink_cursor = null;
    }

    /// Returns true when the user hides the dock. The shell keeps running.
    pub fn view(self: *TerminalPane, c: *ui.Context, locale: i18n.Locale, height: f32) bool {
        const th = c.theme;
        const style: ui.text_system.TextStyle = .{
            .size = self.prefs.font_size orelse th.font_size,
            .weight = @fromBackingInt(@intCast(std.math.clamp(self.prefs.font_weight, 100, 900))),
            .mono = true,
            .font = .{ .family = self.font.family, .fallbacks = self.font.fallbacks, .features = self.prefs.font_features },
        };
        const metrics: grid.Metrics = .{
            .cell_w = @max(1, c.text.width("M", style)),
            .cell_h = @max(1, style.size * self.prefs.line_height),
            .pad = th.controls.gap,
        };
        const bar_height: f32 = 32;
        c.key("terminal-dock");
        const pane = ui.div(c).wFull().h(height).shrink(0).clip().bg(th.content_background orelse th.background);
        defer pane.end();
        c.node(pane.index).name = locale.text(.terminal_pane);
        c.node(pane.index).semantic = .group;
        const width = if (c.rectOf(pane.id())) |r| r.w else c.size.w;
        c.node(pane.index).built_width = width;
        const screen_h = @max(0, height - bar_height - th.controls.stroke);
        self.size = metrics.size(width, screen_h);
        const hidden = blk: {
            const bar = ui.div(c).row().wFull().h(bar_height).px(th.controls.inset)
                .shrink(0).itemsCenter().gap(th.controls.inset)
                .bg(th.title_background orelse th.surface);
            defer bar.end();
            const tab = ui.div(c).row().itemsCenter().gap(th.controls.gap).px(th.controls.gap)
                .h(24).shrink(1).clip().rounded(th.radius).bg(th.tab_selected_background orelse th.surface);
            ui.icon(c, .terminal, null);
            const title = if (self.status == .running or self.status == .exited)
                c.alloc().dupe(u8, self.shell_name) catch @panic("terminal title: out of memory")
            else
                locale.text(.terminal);
            ui.text(c, title, .{ .truncate = true });
            tab.end();
            if (self.prefs.breadcrumbs and self.screen.title.len != 0 and
                (self.status == .running or self.status == .exited))
            {
                const crumb = ui.div(c).shrink(1).clip();
                ui.textf(c, .{ .color = th.muted, .truncate = true }, "› {s}", .{self.screen.title.slice()});
                crumb.end();
            }
            if (self.send_failed)
                ui.text(c, locale.text(.terminal_send_failed), .{ .color = th.muted, .truncate = true });
            ui.spacer(c);
            if (self.accessible_mode and self.screen.history_len != 0 and !self.screen.alternate) {
                const previous = if (locale == .en) "Previous terminal page" else "上一页终端记录";
                const next = if (locale == .en) "Next terminal page" else "下一页终端记录";
                const page: i32 = @max(1, self.screen.size.rows);
                if (ui.iconButton(c, "history-older", previous, .chevron_left, .{
                    .size = 26,
                    .disabled = self.screen.scroll_offset >= self.screen.history_len,
                }).clicked) self.scroll = page;
                if (ui.iconButton(c, "history-newer", next, .chevron_right, .{
                    .size = 26,
                    .disabled = self.screen.scroll_offset == 0,
                }).clicked) self.scroll = -page;
            }
            break :blk ui.iconButton(c, "hide", locale.text(.close_terminal), .close, .{
                .size = 26,
            }).clicked;
        };
        ui.divider(c);
        if (self.status == .running or self.status == .exited)
            self.drawScreen(c, locale, style, metrics, width, screen_h, hidden);
        if (self.status != .running) {
            const actions = ui.div(c).wFull().p(th.controls.gap).itemsStart().gap(th.controls.inset);
            defer actions.end();
            const message = switch (self.status) {
                .idle, .starting => locale.text(.terminal_starting),
                .failed => locale.text(.terminal_start_failed),
                .exited => locale.text(.terminal_closed),
                .restricted => if (locale == .zh_cn) "受限模式下无法启动终端。" else "The terminal is unavailable in Restricted Mode.",
                .running => unreachable,
            };
            ui.text(c, message, .{ .color = th.muted, .wrap = true });
            if ((self.status == .failed or self.status == .exited) and
                ui.button(c, locale.text(.restart_terminal), .{ .key = "start" }).clicked)
            {
                self.status = .starting;
                self.focus_input = true;
            }
        }
        return hidden;
    }

    fn drawScreen(self: *TerminalPane, c: *ui.Context, locale: i18n.Locale, style: ui.text_system.TextStyle, metrics: grid.Metrics, width: f32, height: f32, hidden: bool) void {
        const running = self.status == .running and !hidden;
        c.key("terminal-screen");
        const box = ui.div(c).wFull().h(0).grow(1).clip();
        defer box.end();
        const hit = box.interact(.{ .name = locale.text(.terminal_screen), .focusable = !hidden, .cursor = .text });
        c.node(box.index).semantic = .group;
        if (running) {
            c.keyboard_owner = hit.id;
            if (self.prefs.option_as_meta) c.meta_owner = hit.id;
            if (self.focus_input) {
                self.focus_input = false;
                c.setFocus(hit.id);
            }
        }
        const viewport: Viewport = .{ .size = self.screen.size, .history = self.screen.history_len, .offset = self.screen.scroll_offset, .alternate = self.screen.alternate };
        if (!std.meta.eql(viewport, self.viewport)) {
            self.viewport = viewport;
            self.selection = null;
            self.selection_drag = null;
            self.link_press = null;
            self.last_mouse_cell = null;
        }
        const rect = c.rectOf(hit.id);
        const unblocked = !hidden and c.modal_scope == std.math.maxInt(u32);
        if (rect) |r| self.pointer(c, hit, r, metrics, unblocked, running);
        if (unblocked and c.focus == hit.id and c.preedit(hit.id) == null and c.input.ime_commit == null and
            c.input.keyPressed(.c, .{ .ctrl = true, .shift = true })) self.copySelection(c);
        if (running and unblocked and c.keyboard_target == hit.id and c.focus == hit.id) self.capture(c, hit.id);

        const focused = running and c.focus == hit.id and c.window_active and unblocked;
        grid.draw(c, box.index, self.screen, style, metrics, focused, .{
            .selection = self.selection,
            .cursor_on = self.cursorOn(c, focused),
            .minimum_contrast = self.prefs.minimum_contrast,
        });
        self.scrollbar(c, locale, hit, width, if (self.status == .exited and rect != null) rect.?.h else height, metrics.pad, unblocked);
    }

    fn cursorOn(self: *TerminalPane, c: *ui.Context, focused: bool) bool {
        const cursor = if (focused and !self.screen.scrolled) self.screen.cursor else null;
        if (cursor == null or !std.meta.eql(cursor, self.blink_cursor) or c.input.hasEvents()) {
            self.blink_cursor = cursor;
            self.blink_epoch = c.time_ms;
        }
        const current = cursor orelse return false;
        const blink = switch (self.prefs.blinking) {
            .off => false,
            .on => true,
            .terminal_controlled => current.blink,
        };
        if (!blink or c.preedit(c.focus) != null) return true;
        const elapsed = c.time_ms -| self.blink_epoch;
        const delay: u32 = @intCast(blink_half_period_ms - elapsed % blink_half_period_ms);
        c.frame_after_ms = @min(c.frame_after_ms orelse delay, delay);
        return elapsed / blink_half_period_ms % 2 == 0;
    }

    fn copySelection(self: *TerminalPane, c: *ui.Context) void {
        const clipboard = c.clipboard orelse return;
        const selection = self.selection orelse return;
        const text = screen_text.copy(c.alloc(), self.screen, selection) catch @panic("copy terminal selection: out of memory");
        if (text.len != 0 and clipboard.write(text) and !self.prefs.keep_selection_on_copy) self.selection = null;
    }

    fn pointer(self: *TerminalPane, c: *ui.Context, hit: ui.input.Interaction, rect: ui.Rect, m: grid.Metrics, unblocked: bool, running: bool) void {
        const in = &c.input;
        const cell = cellAt(self.screen, rect, m, in.pointer, false);
        const edge = cell orelse cellAt(self.screen, rect, m, in.pointer, true);
        const hover = unblocked and hit.hovered and c.hot == hit.id;
        const mods = terminalMods(in.pointer_mods);
        const allow_app = running and unblocked and !self.screen.scrolled and self.screen.mouse_reporting;
        const allow_link = !allow_app or mods.shift or self.prefs.open_links_in_mouse_mode;
        const link_mods = mods.ctrl and !mods.alt and !in.pointer_mods.super;

        if (in.pressed and hover and c.active == hit.id) {
            self.link_press = null;
            self.selection = null;
            self.selection_drag = null;
            if (cell) |index| {
                if (link_mods and allow_link and self.link == null) {
                    const len = screen_text.linkAt(self.screen, index, &self.link_buffer);
                    if (len != 0) self.link_press = .{ .index = index, .len = len };
                }
                if (self.link_press == null) {
                    if (allow_app and !mods.shift) {
                        self.reported_buttons.left = true;
                        self.mouse(index, mods, .{ .press = .left });
                    } else {
                        self.selection_drag = index;
                    }
                }
            }
        }
        if (self.link_press) |press| {
            if (in.released) {
                if (hover and c.released_active == hit.id and cell == press.index and link_mods and allow_link) {
                    var release_url: [link_capacity]u8 = undefined;
                    const len = screen_text.linkAt(self.screen, press.index, &release_url);
                    if (std.mem.eql(u8, self.link_buffer[0..press.len], release_url[0..len]))
                        self.link = self.link_buffer[0..press.len];
                }
                self.link_press = null;
            } else if (!in.pointer_down or !hover or cell != press.index) self.link_press = null;
        }

        if (self.selection_drag) |start| {
            const finishing = in.released and c.released_active == hit.id;
            if (unblocked and ((in.pointer_down and c.active == hit.id) or finishing)) if (edge) |index| {
                const anchor = screen_text.glyphStart(self.screen, start);
                const end = screen_text.glyphStart(self.screen, index);
                if (index != start or self.selection != null) {
                    const first = @min(anchor, end);
                    const last = @max(anchor, end);
                    self.selection = .{ .start = first, .end = last + @as(usize, self.screen.cells[last].width) -| 1 };
                }
            };
            if (finishing and unblocked and self.prefs.copy_on_select) self.copySelection(c);
            if (!in.pointer_down or c.active != hit.id or !unblocked) self.selection_drag = null;
        }

        if (running) if (edge) |index| self.releaseMouse(index, mods, .{
            .left = in.pointer_down,
            .middle = in.secondary_down.middle,
            .right = in.secondary_down.right,
        });
        if (allow_app and !mods.shift and hover) if (in.secondary_pressed) |button| {
            if (cell) |index| {
                c.setFocus(hit.id);
                switch (button) {
                    .middle => self.reported_buttons.middle = true,
                    .right => self.reported_buttons.right = true,
                }
                self.mouse(index, mods, .{ .press = if (button == .middle) .middle else .right });
            }
        };
        const move = if (allow_app and self.selection_drag == null and self.link_press == null)
            if (self.reported_buttons != (MouseButtons{})) edge else if (hover and !mods.shift) cell else null
        else
            null;
        if (move != self.last_mouse_cell) {
            self.last_mouse_cell = move;
            if (move) |index| self.mouse(index, mods, .move);
        }

        if (unblocked and hit.hovered and (in.wheel.x != 0 or in.wheel.y != 0)) {
            const app = allow_app and !mods.shift and hover and edge != null;
            // The engine resolves live mode against PTY state, not a possibly stale snapshot.
            const remote = running and !mods.shift and hover and edge != null and
                (app or !self.screen.alternate or self.prefs.alternate_scroll == .on);
            if (remote) {
                const fraction = if (app) &self.report_wheel_fraction else &self.wheel_fraction;
                const unit = if (app) ui.input.wheel_points_per_notch else m.cell_h;
                const x = stepWheel(&fraction.x, in.wheel.x, unit, self.prefs.scroll_multiplier);
                const y = stepWheel(&fraction.y, -in.wheel.y, unit, self.prefs.scroll_multiplier);
                if (x != 0 or y != 0) self.mouse(edge.?, mods, .{ .wheel = .{ .x = x, .y = y } });
            } else if (!self.screen.alternate) {
                self.scroll +|= stepWheel(&self.wheel_fraction.y, -in.wheel.y, m.cell_h, self.prefs.scroll_multiplier);
            }
        }
    }

    fn releaseMouse(self: *TerminalPane, index: usize, mods: vt.Mods, held: MouseButtons) void {
        inline for (@typeInfo(MouseButtons).@"struct".field_names) |name| {
            if (@field(self.reported_buttons, name) and !@field(held, name)) {
                self.mouse(index, mods, .{ .release = @field(vt.Mouse.Button, name) });
                @field(self.reported_buttons, name) = false;
            }
        }
    }

    fn mouse(self: *TerminalPane, index: usize, mods: vt.Mods, action: vt.Mouse.Action) void {
        const cols = self.screen.size.cols;
        if (cols == 0 or self.screen.size.rows == 0) return;
        const cell = @min(index, @as(usize, cols) * self.screen.size.rows - 1);
        self.reported_mouse_cell = cell;
        self.append(.{ .send = .{ .mouse = .{ .row = @intCast(cell / cols), .col = @intCast(cell % cols), .mods = mods, .action = action } } });
    }

    fn scrollbar(self: *TerminalPane, c: *ui.Context, locale: i18n.Locale, screen_hit: ui.input.Interaction, width: f32, height: f32, pad: f32, unblocked: bool) void {
        const history = self.screen.history_len;
        if (!c.input.pointer_down and !c.input.released) self.thumb_grab = null;
        if (self.screen.alternate or self.prefs.scrollbar == .never or height <= 0 or width <= pad) {
            self.thumb_grab = null;
            return;
        }
        const always = self.prefs.scrollbar == .always or
            (self.prefs.scrollbar == .system and !self.system_auto_hide_scrollbars);
        if (!always and (history == 0 or (!screen_hit.hovered and self.screen.scroll_offset == 0 and self.thumb_grab == null))) return;

        const w = @min(8, pad);
        if (w <= 0) return;
        c.key("terminal-scrollbar");
        const track = ui.div(c).absolute(width - w, 0).size(w, height).bg(c.theme.surface);
        defer track.end();
        const hit = track.interact(.{ .name = locale.text(.terminal_scrollbar), .focusable = false, .preserve_focus = true, .cursor = .resize_ns });
        const rows: f32 = @floatFromInt(self.screen.size.rows);
        const count: f32 = @floatFromInt(history);
        const thumb_h = std.math.clamp(height * rows / @max(1, rows + count), @min(height, 20), height);
        const travel = height - thumb_h;
        const offset: f32 = @floatFromInt(@min(history, self.screen.scroll_offset));
        const y = if (history == 0) 0 else travel * (1 - offset / count);
        if (unblocked and travel > 0 and (c.active == hit.id or c.released_active == hit.id)) {
            if (c.rectOf(hit.id)) |old| {
                const local = c.input.pointer.y - old.y;
                if (c.input.pressed) self.thumb_grab = if (local >= y and local <= y + thumb_h) local - y else thumb_h / 2;
                if (self.thumb_grab) |grab| {
                    const ratio = std.math.clamp((local - grab) / travel, 0, 1);
                    const wanted: i32 = @intFromFloat(@round(count * (1 - ratio)));
                    self.scroll = wanted - @as(i32, @intCast(self.screen.scroll_offset));
                }
            }
        }
        if (c.input.released or !unblocked) self.thumb_grab = null;
        ui.div(c).absolute(0, y).size(w, thumb_h).rounded(w / 2)
            .bg(if (self.thumb_grab != null) c.theme.accent else c.theme.muted).end();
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
            if (event.mods.super or event.mods.alt_gr) continue;
            if (event.key == .c and event.mods == (ui.input.Mods{ .ctrl = true, .shift = true })) continue;
            if ((event.key == .v and event.mods.ctrl and event.mods.shift and !event.mods.alt) or
                (event.key == .insert and event.mods == (ui.input.Mods{ .shift = true })))
            {
                self.append(.paste);
                continue;
            }
            if (event.key == .tab and event.mods.ctrl and !event.mods.alt) continue;
            // Rust's option_as_meta is macOS-only. Here it opts into Windows Alt+text;
            // Windows Alt-modified special keys and true Ctrl+Alt keep their modifiers.
            const mods = terminalMods(event.mods);
            if (std.meta.stringToEnum(vt.Key, @tagName(event.key))) |key| {
                self.append(.{ .send = .{ .key = .{ .value = key, .mods = mods } } });
            } else if (mods.ctrl or (mods.alt and self.prefs.option_as_meta)) {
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

fn terminalMods(mods: ui.input.Mods) vt.Mods {
    return .{ .shift = mods.shift, .alt = mods.alt and !mods.alt_gr, .ctrl = mods.ctrl and !mods.alt_gr };
}

/// Keep the signed sub-line remainder, including when the wheel changes direction.
fn stepWheel(fraction: *f32, points: f32, unit: f32, multiplier: f32) i32 {
    const rows = std.math.clamp(points * multiplier / unit, -100, 100) + fraction.*;
    const whole = @trunc(rows);
    fraction.* = rows - whole;
    return @intFromFloat(whole);
}

fn cellAt(screen: vt.Screen, box: ui.Rect, m: grid.Metrics, point: ui.Point, clamp: bool) ?usize {
    const cols = screen.size.cols;
    const rows = screen.size.rows;
    if (cols == 0 or rows == 0 or screen.cells.len < @as(usize, rows) * cols) return null;
    const x = @floor((point.x - box.x - m.pad) / m.cell_w);
    const y = @floor((point.y - box.y - m.pad) / m.cell_h);
    const max_x: f32 = @floatFromInt(cols - 1);
    const max_y: f32 = @floatFromInt(rows - 1);
    if (!clamp and (x < 0 or y < 0 or x > max_x or y > max_y)) return null;
    return @as(usize, @intFromFloat(std.math.clamp(y, 0, max_y))) * cols + @as(usize, @intFromFloat(std.math.clamp(x, 0, max_x)));
}

test "terminal blink schedules its deadline and breadcrumbs follow OSC titles" {
    const t = std.testing;
    const cells: [1]vt.Cell = @splat(.{});
    var pane: TerminalPane = .{
        .status = .running,
        .focus_input = true,
        .screen = .{ .size = .{ .cols = 1, .rows = 1 }, .cells = &cells, .cursor = .{ .blink = true } },
        .prefs = .{ .breadcrumbs = true },
    };
    @memcpy(pane.screen.title.bytes[0..7], "project");
    pane.screen.title.len = 7;
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    const view = ui.View.init(&pane, struct {
        fn draw(p: *TerminalPane, c: *ui.Context) void {
            _ = p.view(c, .en, 280);
        }
    }.draw);
    tester.frame(view);
    try tester.expectText("› project");
    try t.expectEqual(@as(?u32, 500), tester.ctx.frame_after_ms);
    tester.ctx.time_ms = 501;
    tester.frame(view);
    try t.expectEqual(@as(?u32, 499), tester.ctx.frame_after_ms);
    try t.expect(!pane.cursorOn(&tester.ctx, true));
    try t.expect(tester.ctx.ime_caret != null);
    tester.typeText("x");
    try t.expect(pane.cursorOn(&tester.ctx, true));
    pane.prefs.blinking = .off;
    pane.prefs.breadcrumbs = false;
    tester.frame(view);
    try t.expect(tester.ctx.frame_after_ms == null and !tester.has("› project"));
}

test {
    _ = @import("terminal_pane_test.zig");
}
