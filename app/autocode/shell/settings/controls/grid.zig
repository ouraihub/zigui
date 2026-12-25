//! Shared preference fields. The settings page owns language selection and pending edits.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const E = @import("autocode_settings_contract").editor;
const Page = @import("../settings_page.zig").Page;
const rows = @import("rows.zig");
const stepper = @import("number.zig").stepper;
const tr = @import("autocode_i18n").localized;

pub const Grid = struct {
    p: *Page,
    c: *ui.Context,
    l: Locale,
    width: f32,
    stacked: bool,
    nested: bool = false,

    pub fn language(g: Grid) ?[]const u8 {
        return g.p.editor_language;
    }

    fn text(g: Grid, title: E.Title) []const u8 {
        return if (g.l == .en) title.en else title.zh;
    }

    pub fn languagePicker(g: Grid) ui.Id {
        const box = rows.row(g.c, g.stacked);
        defer box.end();
        const label = rows.label(g.c, g.stacked);
        rows.name(g.c, tr(g.l, "Language", "语言"));
        rows.detail(g.c, tr(
            g.l,
            "Language-specific rows edit this language's overrides. " ++
                "All Languages edits the defaults.",
            "按语言的设置项会修改该语言的覆盖值。「所有语言」修改默认值。",
        ));
        label.end();
        const names = g.p.editor_languages;
        const choices = g.c.alloc().alloc([]const u8, names.len + 1) catch
            @panic("editor settings: out of memory");
        choices[0] = tr(g.l, "All Languages", "所有语言");
        @memcpy(choices[1..], names);
        var current: usize = 0;
        if (g.language()) |name| for (names, 1..) |item, i| if (std.mem.eql(u8, item, name)) {
            current = i;
        };
        const pick = rows.select(
            g.c,
            "editor-language",
            tr(g.l, "Language", "语言"),
            choices,
            current,
            "",
            g.width,
        );
        if (pick.picked) |i| g.p.editor_language = if (i == 0) null else names[i - 1];
        return pick.id;
    }

    pub fn row(g: Grid, id: E.Id) void {
        const f = E.field(id);
        const available = E.available.contains(id);
        const agent_chat = E.agent_chat.groupIndex(f) != null;
        const box = rows.row(g.c, g.stacked);
        defer box.end();
        if (g.nested) _ = box.px(16).bg(g.c.theme.surface.withAlpha(0.42));
        const label = rows.label(g.c, g.stacked);
        rows.name(g.c, g.text(f.title));
        rows.detail(g.c, g.text(f.detail));
        if (id == .language_servers and g.language() != null) {
            for (g.p.editor_languages, 0..) |name, i| {
                if (i >= g.p.editor_language_servers.len or
                    !std.mem.eql(u8, name, g.language().?)) continue;
                rows.detail(g.c, if (g.p.editor_language_servers[i]) |selected|
                    g.c.alloc().print("{s}{s}", .{
                        tr(g.l, "Selected server: ", "选用的服务器："),
                        selected,
                    }) catch @panic("editor settings: out of memory")
                else
                    tr(g.l, "No language server selected", "未选用语言服务器"));
                break;
            }
        }
        if (!available and id != .use_system_window_tabs and id != .fullscreen_mode and
            (f.kind != .json or id == .debuggers or f.group >= E.groups.len))
            rows.detail(g.c, if (agent_chat)
                tr(
                    g.l,
                    "Unavailable in this build. Saved settings are preserved.",
                    "此版本不可用，保留已保存的设置。",
                )
            else
                tr(g.l, "Not yet supported in this build; settings only.", "当前版本尚不支持，仅保留设置值。"));
        label.end();
        const scope = if (f.scope == .language) g.language() else null;
        const overridden =
            (scope != null or agent_chat or
                (E.panels.groupIndex(f) != null and f.default == null)) and
            g.p.editor_settings.explicit(id, scope) != null;
        const controls = ui.div(g.c).row().itemsCenter().gap(6).shrink(0);
        defer controls.end();
        g.c.key(@tagName(id));
        if (overridden and g.reset(f)) return g.change(id, null);
        const value = g.p.editor_settings.get(id, scope);
        if (agent_chat and !available) {
            const display = if (value) |v| switch (v) {
                .flag => if (v.flag) tr(g.l, "On", "开") else tr(g.l, "Off", "关"),
                .choice => g.text(f.kind.choice[v.choice].title),
                .number => g.c.alloc().print("{d:.0}", .{v.number}) catch
                    @panic("agent chat settings: out of memory"),
                .text => v.text,
                else => unreachable,
            } else tr(g.l, "Not set", "未设置");
            const summary = ui.div(g.c).maxW(g.width).clip();
            rows.detail(g.c, display);
            summary.end();
            return;
        }
        switch (f.kind) {
            .text => g.textField("text", g.text(f.title), value.?.text, id),
            .json => if (ui.button(g.c, tr(g.l, "Edit in settings.json", "在 settings.json 中编辑"), .{
                .key = "json",
                .accessible_name = std.fmt.allocPrint(g.c.alloc(), "{s}{s}", .{
                    tr(g.l, "Edit in settings.json: ", "在 settings.json 中编辑："),
                    g.text(f.title),
                }) catch @panic("editor settings: out of memory"),
                .height = rows.control_height,
                .pad_x = 12,
                .truncate = true,
            }).clicked) {
                g.p.requested = .edit_appearance_json;
            },
            .toggle => {
                var on = value.?.flag;
                if (ui.toggleStyled(g.c, g.text(f.title), &on, .{
                    .key = "toggle",
                    .show_label = false,
                    .track_width = 32,
                }).clicked)
                    g.change(id, .{ .flag = on });
            },
            .choice => |choices| {
                const labels = g.c.alloc().alloc([]const u8, choices.len) catch
                    @panic("editor settings: out of memory");
                for (choices, labels) |choice, *item| item.* = g.text(choice.title);
                const current: ?usize = if (value) |v| if (v == .text) 2 else v.choice else null;
                if (rows.select(
                    g.c,
                    "choice",
                    g.text(f.title),
                    labels,
                    current,
                    tr(g.l, "Inherit", "继承"),
                    if (id == .title_bar_button_layout and current == 2)
                        @min(g.width, 125)
                    else
                        g.width,
                ).picked) |i| {
                    if (i != current) g.change(id, .{ .choice = @intCast(i) });
                }
                if (id == .title_bar_button_layout and current == 2)
                    g.textField(
                        "custom_button_layout",
                        tr(g.l, "Custom Button Layout", "自定义按钮布局"),
                        value.?.text,
                        id,
                    );
            },
            .number => |n| {
                var fmt_value = value.?.number;
                if (id == .activity_bar_icon_size) {
                    const automatic = fmt_value == 0;
                    if (ui.button(g.c, tr(g.l, "Auto", "自动"), .{
                        .key = "auto",
                        .height = rows.control_height,
                        .disabled = automatic,
                    }).clicked)
                        g.change(id, .{ .number = 0 });
                    if (automatic) fmt_value = @min(n.max, @max(n.min, g.c.theme.font_size * 1.25));
                }
                const next = if (id == .git_inline_blame_delay_ms)
                    stepper(
                        g.p,
                        g.c,
                        g.l,
                        @tagName(id),
                        g.text(f.title),
                        fmt_value,
                        n.step,
                        n.min,
                        n.max,
                        "{d:.0}ms",
                    )
                else if (n.integer)
                    stepper(
                        g.p,
                        g.c,
                        g.l,
                        @tagName(id),
                        g.text(f.title),
                        fmt_value,
                        n.step,
                        n.min,
                        n.max,
                        "{d:.0}",
                    )
                else
                    stepper(
                        g.p,
                        g.c,
                        g.l,
                        @tagName(id),
                        g.text(f.title),
                        fmt_value,
                        n.step,
                        n.min,
                        n.max,
                        "{d}",
                    );
                if (next) |number| g.change(id, .{ .number = number });
            },
        }
    }

    fn textField(g: Grid, key: []const u8, label: []const u8, value: []const u8, id: E.Id) void {
        const c = g.c;
        const draft_key = @tagName(id);
        const max_width: f32 = if (id == .title_bar_button_layout) 155 else 220;
        const box = ui.div(c).w(@min(g.width, max_width)).h(rows.control_height).shrink(0);
        defer box.end();
        if (g.p.terminal_number) |*draft| {
            if (std.mem.eql(u8, draft.key, draft_key)) {
                const edit = ui.textField(c, label, &draft.buffer, .{ .key = key, .inset = true });
                if (edit.submitted) {
                    const text_value = c.alloc().dupe(u8, draft.buffer.text()) catch
                        @panic("editor settings: out of memory");
                    g.change(id, .{ .text = text_value });
                }
                if (edit.submitted or c.focus != edit.id or
                    (!edit.composing and c.input.keyPressed(.escape, .{})))
                {
                    draft.buffer.deinit();
                    g.p.terminal_number = null;
                    c.changed = true;
                }
                return;
            }
        }
        if (ui.button(c, if (value.len == 0) tr(g.l, "Edit", "编辑") else value, .{
            .key = key,
            .accessible_name = label,
            .height = rows.control_height,
            .truncate = true,
        }).clicked) {
            if (g.p.terminal_number) |*draft| draft.buffer.deinit();
            g.p.terminal_number = .{ .key = draft_key, .buffer = .init(c.gpa) };
            g.p.terminal_number.?.buffer.setText(value) catch
                @panic("editor settings: out of memory");
        }
    }

    fn reset(g: Grid, f: *const E.Field) bool {
        const label = std.fmt.allocPrint(g.c.alloc(), "{s}{s}", .{
            tr(g.l, "Reset ", "重置"),
            g.text(f.title),
        }) catch @panic("editor settings: out of memory");
        return ui.iconButton(g.c, "reset", label, .undo, .{ .size = 18 }).clicked;
    }

    fn change(g: Grid, id: E.Id, value: ?E.Value) void {
        g.p.requested = .{ .editor = .{
            .id = id,
            .language = if (E.field(id).scope == .language) g.language() else null,
            .value = value,
        } };
    }
};
