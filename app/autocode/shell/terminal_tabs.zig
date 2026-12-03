//! Dock tab metadata and intents. Only the host creates or stops shell processes.
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const tr = @import("settings_content.zig").localized;

pub const State = struct {
    pub const capacity = 8;
    pub const Tab = struct { id: u64, name: []const u8 };
    pub const Action = union(enum) { new, select: u64, close: u64 };

    storage: [capacity]Tab = undefined,
    len: usize = 0,
    active: u64 = 0,
    action: ?Action = null,
    reveal: bool = false,

    pub fn draw(s: *State, c: *ui.Context, l: Locale, width: f32, restricted: bool) void {
        const m = c.theme.controls;
        const compact = width < 235;
        if (s.len != 0) {
            c.key("terminal-tabs");
            // Reserve room for + and hide even when many tabs overflow a side dock.
            const rail = ui.div(c).row().hFull().itemsCenter().gap(m.inset).shrink(1)
                .maxW(@max(0, width - 2 * 26 - 6 * m.inset)).scrollX();
            defer rail.end();
            for (s.storage[0..s.len]) |item| {
                c.keyInt(item.id);
                const row = ui.div(c).row().itemsCenter().shrink(0).rounded(c.theme.radius);
                defer row.end();
                const selected = item.id == s.active;
                if (selected) {
                    _ = row.bg(c.theme.tab_selected_background orelse c.theme.surface);
                    if (s.reveal) {
                        s.reveal = !c.revealScrollChild(rail.id(), row.id());
                        if (s.reveal) c.changed = true;
                    }
                }
                const label = c.alloc().print("{s} {d} — {s}", .{ l.text(.terminal), item.id, item.name }) catch @panic("terminal tab label");
                const tab = ui.workbench_controls.tabContent(c, "session", label, selected);
                _ = tab.box.h(24).gap(m.inset).px(m.inset).maxW(if (compact) 25 else 200).clip();
                if (!compact) ui.icon(c, .terminal, null);
                if (compact) ui.textf(c, .{}, "{d}", .{item.id}) else ui.text(c, label, .{ .truncate = true });
                tab.box.end();
                if (tab.response.clicked) s.action = .{ .select = item.id };
                const close = c.alloc().print("{s}: {s}", .{ tr(l, "Close terminal session", "关闭终端会话"), label }) catch @panic("terminal close label");
                if (ui.iconButton(c, "close-session", close, .close, .{ .size = 20 }).clicked) s.action = .{ .close = item.id };
            }
        }
        const label = tr(l, "New Terminal", "新建终端");
        const full = s.len == capacity;
        const add = ui.iconButton(c, "new-terminal", label, .plus, .{ .size = 24, .disabled = full or restricted });
        ui.tooltip(c, add.id, if (full) tr(l, "Terminal session limit reached (8)", "终端会话已达上限（8 个）") else label);
        if (add.clicked) s.action = .new;
    }
};

test "terminal tabs keep the new-session button visible and reveal selection in a narrow dock" {
    const t = @import("std").testing;
    var tabs: State = .{ .len = State.capacity - 1, .active = 7, .reveal = true };
    for (&tabs.storage, 1..) |*item, id| item.* = .{ .id = id, .name = "cmd.exe" };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 112, .h = 100 } });
    defer tester.deinit();
    const view = ui.View.init(&tabs, struct {
        fn draw(s: *State, c: *ui.Context) void {
            const row = ui.div(c).row().wFull().h(32);
            defer row.end();
            s.draw(c, .en, c.size.w, false);
        }
    }.draw);
    tester.frame(view);
    try tester.click("New Terminal");
    try t.expect(tabs.action.? == .new);
    tabs.action = null;
    try tester.click("Close terminal session: Terminal 7 — cmd.exe");
    try t.expectEqual(@as(u64, 7), tabs.action.?.close);
    tabs.action = null;
    tabs.len = State.capacity;
    tester.frame(view);
    try tester.click("New Terminal");
    try t.expect(tabs.action == null);
}
