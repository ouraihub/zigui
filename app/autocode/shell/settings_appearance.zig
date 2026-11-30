//! Appearance settings controls. Values are immutable until the host confirms a save.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const settings = @import("autocode_settings_contract");
const A = settings.AppearanceSettings;
const nav = @import("settings_nav.zig");
const Page = @import("settings_page.zig").Page;
const rows = @import("settings_rows.zig");
const stepper = @import("settings_terminal.zig").terminalStepper;
const tr = @import("settings_content.zig").localized;

pub const FontTarget = enum { buffer, ui, markdown, code };

pub fn draw(page: *Page, c: *ui.Context, locale: Locale, theme_name: []const u8, pane: ui.Div, entry: nav.Entry, width: f32) ui.Id {
    const theme = c.theme;
    defer c.theme = theme;
    const layout = rows.setup(c, pane, width);
    const header = rows.header(c, locale, tr(locale, "Reload settings from JSON", "从 JSON 重新加载设置"));
    if (header.edit) page.requested = .edit_appearance_json;
    if (header.reload) page.requested = .reload_appearance_json;
    const body = rows.body(c, locale, entry, tr(locale, "Appearance preferences", "外观设置内容"));
    defer body.end();
    if (page.appearance_save_failed or page.icon_save_failed) rows.detail(c, tr(locale, "Could not save or reload settings.", "无法保存或重新加载设置。"));
    const g: Grid = .{ .p = page, .c = c, .l = locale, .width = layout.width, .stacked = layout.stacked, .content = entry.content() };
    var first = header.id;
    if (g.group(.language, .{ .en = "Language", .zh = "语言" })) {
        const lang = page.appearance_settings.language;
        const pick = g.select("ui_language", .{ .en = "Display language", .zh = "界面语言" }, .{ .en = "Language of menus and settings. Changes apply immediately.", .zh = "菜单和设置的显示语言。更改后立即生效。" }, &.{ tr(locale, "System", "跟随系统"), "English", "简体中文" }, if (lang) |value| 1 + @as(usize, @intCast(@backingInt(value))) else 0, "");
        if (pick.picked) |i| g.change(.{ .ui_language = if (i == 0) null else @fromBackingInt(@intCast(i - 1)) });
        first = pick.id;
    }
    if (g.group(.theme, .{ .en = "Theme", .zh = "主题" })) {
        g.themes(false, theme_name);
        g.themes(true, page.icon_theme);
        if (g.select("density", .{ .en = "UI density", .zh = "界面密度" }, .{ .en = "Spacing between workbench controls for this session.", .zh = "本次会话中工作台控件的间距。" }, &.{ locale.text(.settings_density_default), locale.text(.settings_density_compact) }, @intCast(@backingInt(page.density)), "").picked) |i|
            page.requested = .{ .density = @fromBackingInt(@intCast(i)) };
    }
    if (g.group(.buffer_font, .{ .en = "Buffer Font", .zh = "缓冲区字体" })) g.typeface(false);
    if (g.group(.ui_font, .{ .en = "UI Font", .zh = "界面字体" })) g.typeface(true);
    if (g.group(.markdown_font, .{ .en = "Markdown Preview Font", .zh = "Markdown 预览字体" })) {
        const a = page.appearance_settings;
        g.family(.markdown, a.markdown_family, a.ui.font.family, .{ .en = "Markdown font family", .zh = "Markdown 字体族" }, .{ .en = "Defaults to the UI font family.", .zh = "默认使用界面字体族。" });
        g.family(.code, a.markdown_code_family, a.buffer.font.family, .{ .en = "Code font family", .zh = "代码字体族" }, .{ .en = "Code in Markdown previews. Defaults to the buffer font family.", .zh = "Markdown 预览中的代码。默认使用缓冲区字体族。" });
        if (g.number("markdown_font_size", .{ .en = "Markdown font size", .zh = "Markdown 字号" }, .{ .en = "Defaults to the buffer font size.", .zh = "默认使用缓冲区字号。" }, a.markdown_size orelse a.buffer.size, 6, 96, 1, "{d:.2}", a.markdown_size != null)) |value| g.change(.{ .markdown_font_size = value });
    }
    if (g.group(.text_rendering, .{ .en = "Text Rendering", .zh = "文本渲染" })) {
        g.enumeration(.text_rendering_mode, page.appearance_settings.rendering, .{ .en = "Text rendering mode", .zh = "文本渲染模式" }, .{ .en = "Choose how the edges of text are smoothed.", .zh = "选择文本边缘的抗锯齿方式。" }, &.{ .{ .en = "Platform Default", .zh = "平台默认" }, .{ .en = "Subpixel", .zh = "子像素" }, .{ .en = "Grayscale", .zh = "灰度" } });
    }
    if (g.group(.cursor, .{ .en = "Cursor", .zh = "光标" })) g.cursor();
    if (g.group(.highlighting, .{ .en = "Highlighting", .zh = "高亮" })) g.highlight();
    if (g.group(.guides, .{ .en = "Guides", .zh = "参考线" })) {
        g.toggle(.show_wrap_guides, .{ .en = "Show wrap guides", .zh = "显示换行参考线" }, .{ .en = "Show vertical rulers at the configured columns.", .zh = "在配置的列显示垂直标尺。" });
        const columns = page.appearance_settings.editor.wrap_guides;
        g.json("wrap_guides", .{ .en = "Wrap guides", .zh = "换行参考线" }, .{ .en = "Column positions of the vertical rulers.", .zh = "设置垂直标尺的列位置。" }, if (columns.len == 0) null else std.json.Stringify.valueAlloc(c.alloc(), columns, .{}) catch @panic("appearance: out of memory"));
    }
    if (page.appearance_font_picker.open) {
        if (page.appearance_font_picker.draw(c, locale, page.terminal_families)) |family| g.chooseFamily(page.appearance_font_target.?, family);
    } else page.appearance_font_picker.deinit();
    return first;
}

const Grid = struct {
    p: *Page,
    c: *ui.Context,
    l: Locale,
    width: f32,
    stacked: bool,
    content: nav.Content,

    fn group(g: Grid, section: nav.Content, title: nav.Title) bool {
        return rows.group(g.c, g.l, g.content, .appearance, section, title, section != .language);
    }

    fn change(g: Grid, edit: A.Change) void {
        g.p.requested = .{ .appearance = edit };
    }

    fn row(g: Grid, name: nav.Title, desc: nav.Title) ui.Div {
        const box = rows.row(g.c, g.stacked);
        const label = rows.label(g.c, g.stacked);
        rows.name(g.c, name.text(g.l));
        rows.detail(g.c, desc.text(g.l));
        label.end();
        return box;
    }

    fn select(g: Grid, key: []const u8, name: nav.Title, desc: nav.Title, values: []const []const u8, current: ?usize, placeholder: []const u8) ui.SelectResponse {
        const box = g.row(name, desc);
        defer box.end();
        return rows.select(g.c, key, name.text(g.l), values, current, placeholder, g.width);
    }

    fn enumeration(g: Grid, comptime tag: std.meta.Tag(A.Change), value: anytype, name: nav.Title, desc: nav.Title, comptime names: []const nav.Title) void {
        const T = @TypeOf(value);
        const values = if (T == bool) &[_]bool{ false, true } else std.meta.tags(T);
        comptime std.debug.assert(values.len == names.len);
        var labels: [names.len][]const u8 = undefined;
        for (names, &labels) |title, *label| label.* = title.text(g.l);
        if (g.select(@tagName(tag), name, desc, &labels, if (T == bool) @intFromBool(value) else @intCast(@backingInt(value)), "").picked) |i|
            g.change(@unionInit(A.Change, @tagName(tag), values[i]));
    }

    fn toggle(g: Grid, comptime tag: std.meta.Tag(A.Change), name: nav.Title, desc: nav.Title) void {
        const box = g.row(name, desc);
        defer box.end();
        var value = @field(g.p.appearance_settings.editor, @tagName(tag));
        if (ui.toggleStyled(g.c, name.text(g.l), &value, .{ .key = @tagName(tag), .show_label = false, .track_width = 32 }).clicked)
            g.change(@unionInit(A.Change, @tagName(tag), value));
    }

    // Inner null is an explicit reset; outer null means no interaction.
    fn number(g: Grid, key: []const u8, name: nav.Title, desc: nav.Title, value: f32, min: f32, max: f32, step: f32, comptime fmt: []const u8, reset: bool) ??f32 {
        const box = g.row(name, desc);
        defer box.end();
        const controls = ui.div(g.c).row().itemsCenter().gap(6).shrink(0);
        defer controls.end();
        if (reset and g.resetButton(key, name)) return @as(?f32, null);
        if (stepper(g.p, g.c, g.l, key, name.text(g.l), value, step, min, max, fmt)) |next| return @as(?f32, next);
        return null;
    }

    fn resetButton(g: Grid, key: []const u8, name: nav.Title) bool {
        g.c.key(key);
        const label = std.fmt.allocPrint(g.c.alloc(), "{s}{s}", .{ tr(g.l, "Reset ", "重置"), name.text(g.l) }) catch @panic("appearance: out of memory");
        return ui.iconButton(g.c, "reset", label, .undo, .{ .size = 18 }).clicked;
    }

    fn json(g: Grid, key: []const u8, name: nav.Title, desc: nav.Title, value: ?[]const u8) void {
        const accessible = std.fmt.allocPrint(g.c.alloc(), "{s}{s}", .{ tr(g.l, "Edit in settings.json: ", "在 settings.json 中编辑："), name.text(g.l) }) catch @panic("appearance: out of memory");
        if (rows.jsonRow(g.c, g.l, g.stacked, name.text(g.l), desc.text(g.l), value, key, accessible)) g.p.requested = .edit_appearance_json;
    }

    fn themes(g: Grid, icons: bool, active: ?[]const u8) void {
        var selection = if (icons) g.p.appearance_icons else g.p.appearance_theme;
        const title: nav.Title = if (icons) .{ .en = "Icon theme", .zh = "图标主题" } else .{ .en = "Theme mode", .zh = "主题模式" };
        const desc: nav.Title = if (icons) .{ .en = "File and folder icons use a static or dynamic theme.", .zh = "文件和文件夹图标使用静态或动态图标主题。" } else .{ .en = "Use one theme or switch between light and dark themes.", .zh = "固定使用一个主题，或在浅色和深色主题之间切换。" };
        const variants = [_][]const u8{ tr(g.l, "Static", "静态"), tr(g.l, "Dynamic", "动态") };
        if (g.select(if (icons) "icon-variant" else "theme-variant", title, desc, &variants, @intCast(@backingInt(selection.variant)), "").picked) |i| {
            const variant: A.Variant = @fromBackingInt(@intCast(i));
            if (variant != selection.variant) {
                selection.variant = variant;
                if (variant == .fixed) selection.fixed = active else if (icons) {
                    selection.light = active;
                    selection.dark = active;
                } else if (active) |name| {
                    for (g.p.appearance_themes) |theme| if (std.mem.eql(u8, theme.name, name)) {
                        if (theme.appearance == .light) selection.light = name else selection.dark = name;
                        break;
                    };
                }
                g.change(if (icons) .{ .icon_variant = selection } else .{ .theme_variant = selection });
            }
        }
        const configured = if (icons) g.p.appearance_icons else g.p.appearance_theme;
        if (configured.variant == .fixed) {
            g.themeName(icons, null, configured.fixed);
        } else {
            const options = [_][]const u8{ tr(g.l, "Follow System", "跟随系统"), tr(g.l, "Light", "浅色"), tr(g.l, "Dark", "深色") };
            const label: nav.Title = if (icons) .{ .en = "Icon theme appearance", .zh = "图标主题外观" } else .{ .en = "Theme appearance", .zh = "主题外观" };
            if (g.select(if (icons) "icon-mode" else "theme-mode", label, .{ .en = "Follow the system appearance or choose a side explicitly.", .zh = "跟随系统外观，或手动选择浅色或深色。" }, &options, @intCast(@backingInt(configured.mode)), "").picked) |i|
                g.change(if (icons) .{ .icon_mode = @fromBackingInt(@intCast(i)) } else .{ .theme_mode = @fromBackingInt(@intCast(i)) });
            g.themeName(icons, .light, configured.light);
            g.themeName(icons, .dark, configured.dark);
        }
    }

    fn themeName(g: Grid, icons: bool, side: ?settings.Appearance, value: ?[]const u8) void {
        const label: nav.Title = if (icons) (if (side) |s| switch (s) {
            .light => .{ .en = "Light icon theme", .zh = "浅色图标主题" },
            .dark => .{ .en = "Dark icon theme", .zh = "深色图标主题" },
        } else .{ .en = "File icon theme", .zh = "文件图标主题" }) else if (side) |s| switch (s) {
            .light => .{ .en = "Light theme", .zh = "浅色主题" },
            .dark => .{ .en = "Dark theme", .zh = "深色主题" },
        } else .{ .en = "Theme name", .zh = "主题名称" };
        const capacity = if (icons) g.p.icon_themes.len + 1 else g.p.appearance_themes.len;
        const labels = g.c.alloc().alloc([]const u8, capacity) catch @panic("appearance: out of memory");
        if (capacity == 0) return;
        var i: usize = 0;
        var picked: ?usize = null;
        if (icons) {
            labels[0] = g.l.text(.settings_icons_builtin);
            i = 1;
            if (value == null) picked = 0;
            for (g.p.icon_themes) |entry| {
                labels[i] = entry.name;
                if (std.mem.eql(u8, entry.name, value orelse "")) picked = i;
                i += 1;
            }
        } else {
            for (g.p.appearance_themes) |entry| {
                if (side != null and entry.appearance != side.?) continue;
                labels[i] = entry.name;
                if (std.mem.eql(u8, entry.name, value orelse "")) picked = i;
                i += 1;
            }
        }
        if (i == 0) return;
        const key = if (icons) (if (side) |s| (if (s == .light) "icon-light" else "icon-dark") else "icon-name") else if (side) |s| (if (s == .light) "theme-light" else "theme-dark") else "theme-name";
        const desc: nav.Title = if (side != null) .{ .en = "Theme used when this appearance is active.", .zh = "对应外观启用时使用的主题。" } else .{ .en = "Theme used for all appearances.", .zh = "所有外观均使用此主题。" };
        if (g.select(key, label, desc, labels[0..i], picked, value orelse "").picked) |index| {
            const name = if (icons and index == 0) null else labels[index];
            g.change(if (icons) (if (side) |s| (if (s == .light) .{ .icon_light = name } else .{ .icon_dark = name }) else .{ .icon_name = name }) else if (side) |s| (if (s == .light) .{ .theme_light = name.? } else .{ .theme_dark = name.? }) else .{ .theme_name = name.? });
        }
    }

    fn family(g: Grid, target: FontTarget, configured: ?[]const u8, fallback: ?[]const u8, name: nav.Title, desc: nav.Title) void {
        const box = g.row(name, desc);
        defer box.end();
        const controls = ui.div(g.c).row().itemsCenter().gap(6).shrink(0);
        defer controls.end();
        if (configured != null and g.resetButton(@tagName(target), name)) g.chooseFamily(target, null);
        const shown = configured orelse fallback orelse tr(g.l, "Default", "默认");
        const width = @min(rows.valueWidth(g.c, shown, g.width), @max(0, g.width - if (configured != null) @as(f32, 24) else 0));
        const m = g.c.theme.controls;
        const disabled = g.p.terminal_families.len == 0;
        g.c.key(@tagName(target));
        const button = ui.div(g.c).row().size(width, rows.control_height).shrink(0).px(8).gap(m.inset).itemsCenter().rounded(g.c.theme.radius).bg(g.c.theme.surface).clip();
        defer button.end();
        const hit = button.interact(.{ .name = name.text(g.l), .focusable = !disabled, .cursor = if (disabled) .arrow else .hand });
        g.c.node(button.index).semantic = .{ .button = .{ .disabled = disabled } };
        _ = button.border(if (hit.focused) g.c.theme.focus else g.c.theme.border, if (hit.focused) m.focus_width else m.stroke);
        if (hit.hovered and !disabled) _ = button.bg(g.c.theme.surface_hover);
        const text = ui.div(g.c).grow(1).shrink(1).clip();
        ui.text(g.c, shown, .{ .truncate = true, .color = if (disabled) g.c.theme.muted else g.c.theme.text });
        text.end();
        ui.icon(g.c, .chevrons, null);
        if (hit.clicked and !disabled) {
            g.p.appearance_font_target = target;
            g.p.appearance_font_picker.open = true;
        }
    }

    fn chooseFamily(g: Grid, target: FontTarget, family_name: ?[]const u8) void {
        g.change(switch (target) {
            .buffer => .{ .buffer_font_family = family_name },
            .ui => .{ .ui_font_family = family_name },
            .markdown => .{ .markdown_font_family = family_name },
            .code => .{ .markdown_code_font_family = family_name },
        });
    }

    fn typeface(g: Grid, interface: bool) void {
        const a = g.p.appearance_settings;
        const face = if (interface) a.ui else a.buffer;
        const family_label: nav.Title = if (interface) .{ .en = "UI font family", .zh = "界面字体族" } else .{ .en = "Buffer font family", .zh = "缓冲区字体族" };
        g.family(if (interface) .ui else .buffer, face.font.family, if (interface) "Segoe UI" else "Consolas", family_label, if (interface) .{ .en = "Font family for UI elements.", .zh = "界面元素使用的字体族。" } else .{ .en = "Font family for editor text.", .zh = "编辑器文本使用的字体族。" });
        const size_label: nav.Title = if (interface) .{ .en = "UI font size", .zh = "界面字号" } else .{ .en = "Buffer font size", .zh = "缓冲区字号" };
        if (g.number(if (interface) "ui_font_size" else "buffer_font_size", size_label, .{ .en = "Text size in logical pixels.", .zh = "以逻辑像素为单位的字号。" }, face.size, 6, 96, 1, "{d:.2}", face.size != @as(f32, if (interface) 16 else 15))) |n|
            g.change(if (interface) .{ .ui_font_size = n } else .{ .buffer_font_size = n });
        const weight_label: nav.Title = if (interface) .{ .en = "UI font weight", .zh = "界面字重" } else .{ .en = "Buffer font weight", .zh = "缓冲区字重" };
        if (g.number(if (interface) "ui_font_weight" else "buffer_font_weight", weight_label, .{ .en = "Font weight (100–900).", .zh = "字体的字重（100–900）。" }, @floatFromInt(@backingInt(face.weight)), 100, 900, 50, "{d:.0}", false)) |n|
            g.change(if (interface) .{ .ui_font_weight = @intFromFloat(n.?) } else .{ .buffer_font_weight = @intFromFloat(n.?) });
        if (!interface) {
            const heights = [_][]const u8{ tr(g.l, "Comfortable", "宽松"), tr(g.l, "Standard", "标准"), tr(g.l, "Custom", "自定义") };
            if (g.select("buffer_line_height", .{ .en = "Line height", .zh = "行高" }, .{ .en = "Vertical spacing between editor lines.", .zh = "编辑器文本的行距。" }, &heights, @intCast(@backingInt(a.line_height)), "").picked) |i|
                g.change(if (i == 2) .{ .custom_line_height = face.line_height } else .{ .buffer_line_height = @fromBackingInt(@intCast(i)) });
            if (a.line_height == .custom) {
                if (g.number("custom_line_height", .{ .en = "Custom line height", .zh = "自定义行高" }, .{ .en = "Line height multiplier.", .zh = "行高倍数。" }, face.line_height, 1, 4, 0.05, "{d:.2}", false)) |n|
                    g.change(.{ .custom_line_height = n.? });
            }
        }
        g.json(if (interface) "ui_font_features" else "buffer_font_features", .{ .en = "Font features", .zh = "字体特性" }, .{ .en = "OpenType features to apply when rendering text.", .zh = "渲染文本时启用的 OpenType 特性。" }, null);
        g.json(if (interface) "ui_font_fallbacks" else "buffer_font_fallbacks", .{ .en = "Font fallbacks", .zh = "后备字体" }, .{ .en = "Fallback fonts to use when glyphs are missing.", .zh = "缺少字形时依次使用的后备字体。" }, if (face.font.fallbacks.len != 0) std.mem.join(g.c.alloc(), ", ", face.font.fallbacks) catch @panic("appearance: out of memory") else null);
    }

    fn cursor(g: Grid) void {
        const e = g.p.appearance_settings.editor;
        g.enumeration(.multi_cursor_modifier, e.multi_cursor_modifier, .{ .en = "Multi-cursor modifier", .zh = "多光标修饰键" }, .{ .en = "Hold this key and click to add an editor cursor.", .zh = "按住此键单击可添加编辑器光标。" }, &.{ .{ .en = "Alt", .zh = "Alt" }, .{ .en = "Ctrl", .zh = "Ctrl" } });
        g.toggle(.cursor_blink, .{ .en = "Cursor blink", .zh = "光标闪烁" }, .{ .en = "Blink the editor caret while idle.", .zh = "编辑器光标在空闲时闪烁。" });
        g.toggle(.cursor_animation, .{ .en = "Cursor animation", .zh = "光标动画" }, .{ .en = "Animate the caret as it moves in the editor.", .zh = "光标在编辑器中移动时平滑过渡。" });
        g.enumeration(.cursor_shape, e.cursor_shape, .{ .en = "Cursor shape", .zh = "光标形状" }, .{ .en = "Shape of the editor caret.", .zh = "编辑器光标的形状。" }, &.{ .{ .en = "Bar", .zh = "竖线" }, .{ .en = "Block", .zh = "方块" }, .{ .en = "Underline", .zh = "下划线" }, .{ .en = "Hollow", .zh = "空心" } });
        g.enumeration(.hide_mouse, e.hide_mouse, .{ .en = "Hide mouse", .zh = "隐藏鼠标" }, .{ .en = "When to hide the pointer until the mouse is moved.", .zh = "何时隐藏指针，移动鼠标后恢复显示。" }, &.{ .{ .en = "Never", .zh = "从不" }, .{ .en = "On Typing", .zh = "输入时" }, .{ .en = "On Typing and Action", .zh = "输入和执行操作时" } });
        g.enumeration(.reduce_motion, e.reduce_motion, .{ .en = "Reduce motion", .zh = "减少动画" }, .{ .en = "Reduce nonessential motion, including cursor animation.", .zh = "减少非必要的动画，包括光标动画。" }, &.{ .{ .en = "Off", .zh = "关" }, .{ .en = "On", .zh = "开" } });
    }

    fn highlight(g: Grid) void {
        const e = g.p.appearance_settings.editor;
        if (g.number("unnecessary_code_fade", .{ .en = "Fade unnecessary code", .zh = "淡化无用代码" }, .{ .en = "Dim code marked unnecessary by the language server (0.0–0.9).", .zh = "淡化语言服务器标记的无用代码（0.0–0.9）。" }, e.unnecessary_code_fade, 0, 0.9, 0.05, "{d:.2}", false)) |n|
            g.change(.{ .unnecessary_code_fade = n.? });
        g.enumeration(.current_line_highlight, e.current_line_highlight, .{ .en = "Current line highlight", .zh = "当前行高亮" }, .{ .en = "Choose which part of the active line to highlight.", .zh = "选择当前行的高亮范围。" }, &.{ .{ .en = "None", .zh = "无" }, .{ .en = "Gutter", .zh = "行号区" }, .{ .en = "Line", .zh = "文本区" }, .{ .en = "All", .zh = "全部" } });
        g.toggle(.selection_highlight, .{ .en = "Selection highlight", .zh = "选中内容高亮" }, .{ .en = "Highlight other occurrences of the selected text.", .zh = "高亮选中文本的其他出现位置。" });
        g.toggle(.rounded_selection, .{ .en = "Rounded selection", .zh = "圆角选区" }, .{ .en = "Draw rounded corners on text selections.", .zh = "文本选区使用圆角边缘。" });
        if (g.number("minimum_contrast_for_highlights", .{ .en = "Minimum highlight contrast", .zh = "高亮的最低对比度" }, .{ .en = "Minimum APCA contrast for selected text (0–106).", .zh = "选中文本相对于高亮背景的最低 APCA 对比度（0–106）。" }, e.minimum_contrast_for_highlights, 0, 106, 1, "{d:.1}", false)) |n|
            g.change(.{ .minimum_contrast_for_highlights = n.? });
    }
};
