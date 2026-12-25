//! Appearance settings controls. Values are immutable until the host confirms a save.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const settings = @import("autocode_settings_contract");
const A = settings.AppearanceSettings;
const nav = @import("../../navigation/tree.zig");
const Page = @import("../../settings_page.zig").Page;
const rows = @import("../../controls/rows.zig");
const stepper = @import("../../controls/number.zig").stepper;
const tr = @import("autocode_i18n").localized;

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
        const name: nav.Title = .{ .en = "Interface Language", .zh = "界面语言" };
        const r = g.row(name, .{ .en = "The language of autocode's menus, panels and settings. Some parts update after you reopen them or restart autocode.", .zh = "autocode 的菜单、面板和设置所用的语言。部分内容需要重新打开或重启 autocode 后才会更新。" }, if (lang != null) "ui_language_reset" else null);
        const pick = rows.select(c, "ui_language", name.text(locale), &.{ tr(locale, "System", "跟随系统"), "English", "简体中文" }, if (lang) |value| 1 + @as(usize, @intCast(@backingInt(value))) else 0, "", g.width);
        r.box.end();
        if (r.reset) g.change(.{ .ui_language = null });
        if (pick.picked) |i| g.change(.{ .ui_language = if (i == 0) null else @fromBackingInt(@intCast(i - 1)) });
        first = pick.id;
    }
    if (g.group(.theme, .{ .en = "Theme", .zh = "主题" })) {
        g.themes(false, theme_name);
        g.themes(true, page.icon_theme);
    }
    if (g.group(.buffer_font, .{ .en = "Buffer Font", .zh = "缓冲区字体" })) g.typeface(false);
    if (g.group(.ui_font, .{ .en = "UI Font", .zh = "界面字体" })) g.typeface(true);
    if (g.group(.markdown_font, .{ .en = "Markdown Preview Font", .zh = "Markdown 预览字体" })) {
        const a = page.appearance_settings;
        g.as(.{ .en = "Font Family", .zh = "字体族" }).family(.markdown, a.markdown_family, a.ui.font.family, .{ .en = "Markdown font family", .zh = "Markdown 字体族" }, .{ .en = "Font family for the markdown preview. Falls back to the UI font family.", .zh = "Markdown 预览的字体族。未设置时使用界面字体族。" });
        g.as(.{ .en = "Code Font Family", .zh = "代码字体族" }).family(.code, a.markdown_code_family, a.buffer.font.family, .{ .en = "Code font family", .zh = "代码字体族" }, .{ .en = "Font family for code blocks in the markdown preview. Falls back to the editor font family.", .zh = "Markdown 预览中代码块的字体族。未设置时使用编辑器字体族。" });
        if (g.as(.{ .en = "Font Size", .zh = "字号" }).number("markdown_font_size", .{ .en = "Markdown font size", .zh = "Markdown 字号" }, .{ .en = "Font size for the markdown preview. Falls back to the editor font size.", .zh = "Markdown 预览的字号。未设置时使用编辑器字号。" }, a.markdown_size orelse a.buffer.size, 6, 96, 1, "{d:.2}", a.markdown_size != null)) |value| g.change(.{ .markdown_font_size = value });
    }
    if (g.group(.text_rendering, .{ .en = "Text Rendering", .zh = "文本渲染" })) {
        g.enumeration(.text_rendering_mode, page.appearance_settings.rendering, .{ .en = "Text Rendering Mode", .zh = "文本渲染模式" }, .{ .en = "The text rendering mode to use.", .zh = "使用的文本渲染模式。" }, &.{ .{ .en = "Platform Default", .zh = "平台默认" }, .{ .en = "Subpixel", .zh = "子像素" }, .{ .en = "Grayscale", .zh = "灰度" } });
    }
    if (g.group(.cursor, .{ .en = "Cursor", .zh = "光标" })) g.cursor();
    if (g.group(.highlighting, .{ .en = "Highlighting", .zh = "高亮" })) g.highlight();
    if (g.group(.guides, .{ .en = "Guides", .zh = "参考线" })) {
        g.toggle(.show_wrap_guides, .{ .en = "Show Wrap Guides", .zh = "显示换行参考线" }, .{ .en = "Show wrap guides (vertical rulers).", .zh = "显示换行参考线（垂直标尺）。" });
        const columns = page.appearance_settings.editor.wrap_guides;
        g.json("wrap_guides", .{ .en = "Wrap Guides", .zh = "换行参考线" }, .{ .en = "Character counts at which to show wrap guides.", .zh = "显示换行参考线的字符数位置。" }, if (columns.len == 0) null else std.json.Stringify.valueAlloc(c.alloc(), columns, .{}) catch @panic("appearance: out of memory"));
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
    /// Visible row title when it differs from the control's accessible name. Sections such as
    /// Buffer Font and UI Font both show "Font Size", as in Rust; the control keeps a unique name.
    display: ?nav.Title = null,
    /// Child of the row above (theme name and mode, custom line height), drawn indented on a
    /// tinted surface as Rust nests them.
    nested: bool = false,

    fn as(g: Grid, display: nav.Title) Grid {
        var copy = g;
        copy.display = display;
        return copy;
    }

    fn sub(g: Grid) Grid {
        var copy = g;
        copy.nested = true;
        return copy;
    }

    fn group(g: Grid, section: nav.Content, title: nav.Title) bool {
        return rows.group(g.c, g.l, g.content, .appearance, section, title, section != .language);
    }

    fn change(g: Grid, edit: A.Change) void {
        g.p.requested = .{ .appearance = edit };
    }

    const Row = struct { box: ui.Div, reset: bool };

    /// `reset_key` draws Rust's ↺ right after the title, only while the value is overridden.
    fn row(g: Grid, name: nav.Title, desc: nav.Title, reset_key: ?[]const u8) Row {
        const box = rows.row(g.c, g.stacked);
        if (g.nested) _ = box.px(16).bg(g.c.theme.surface.withAlpha(0.42));
        const label = rows.label(g.c, g.stacked);
        var reset = false;
        if (reset_key) |key| {
            const line = ui.div(g.c).row().itemsCenter().gap(6);
            rows.name(g.c, (g.display orelse name).text(g.l));
            g.c.key(key);
            const text = std.fmt.allocPrint(g.c.alloc(), "{s}{s}", .{ tr(g.l, "Reset ", "重置"), name.text(g.l) }) catch @panic("appearance: out of memory");
            reset = ui.iconButton(g.c, "reset", text, .undo, .{ .size = 18 }).clicked;
            line.end();
        } else rows.name(g.c, (g.display orelse name).text(g.l));
        rows.detail(g.c, desc.text(g.l));
        label.end();
        return .{ .box = box, .reset = reset };
    }

    fn select(g: Grid, key: []const u8, name: nav.Title, desc: nav.Title, values: []const []const u8, current: ?usize, placeholder: []const u8) ui.SelectResponse {
        const r = g.row(name, desc, null);
        defer r.box.end();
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
        const r = g.row(name, desc, null);
        defer r.box.end();
        var value = @field(g.p.appearance_settings.editor, @tagName(tag));
        if (ui.toggleStyled(g.c, name.text(g.l), &value, .{ .key = @tagName(tag), .show_label = false, .track_width = 32 }).clicked)
            g.change(@unionInit(A.Change, @tagName(tag), value));
    }

    // Inner null is an explicit reset; outer null means no interaction.
    fn number(g: Grid, key: []const u8, name: nav.Title, desc: nav.Title, value: f32, min: f32, max: f32, step: f32, comptime fmt: []const u8, reset: bool) ??f32 {
        const r = g.row(name, desc, if (reset) key else null);
        defer r.box.end();
        const next = stepper(g.p, g.c, g.l, key, name.text(g.l), value, step, min, max, fmt);
        if (r.reset) return @as(?f32, null);
        if (next) |n| return @as(?f32, n);
        return null;
    }

    fn json(g: Grid, key: []const u8, name: nav.Title, desc: nav.Title, value: ?[]const u8) void {
        const accessible = std.fmt.allocPrint(g.c.alloc(), "{s}{s}", .{ tr(g.l, "Edit in settings.json: ", "在 settings.json 中编辑："), name.text(g.l) }) catch @panic("appearance: out of memory");
        if (rows.jsonRow(g.c, g.l, g.stacked, (g.display orelse name).text(g.l), desc.text(g.l), value, key, accessible)) g.p.requested = .edit_appearance_json;
    }

    fn themes(g: Grid, icons: bool, active: ?[]const u8) void {
        var selection = if (icons) g.p.appearance_icons else g.p.appearance_theme;
        const title: nav.Title = if (icons) .{ .en = "Icon Theme", .zh = "图标主题" } else .{ .en = "Theme Mode", .zh = "主题模式" };
        const desc: nav.Title = if (icons) .{ .en = "The custom set of icons autocode will associate with files and directories.", .zh = "autocode 为文件和文件夹使用的图标集。" } else .{ .en = "Choose a static, fixed theme or dynamically select themes based on appearance and light/dark modes.", .zh = "选择固定的静态主题，或根据外观和浅色/深色模式动态选择主题。" };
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
            g.sub().themeName(icons, null, configured.fixed);
        } else {
            const options = [_][]const u8{ tr(g.l, "Follow System", "跟随系统"), tr(g.l, "Light", "浅色"), tr(g.l, "Dark", "深色") };
            const label: nav.Title = if (icons) .{ .en = "Icon theme appearance", .zh = "图标主题外观" } else .{ .en = "Theme appearance", .zh = "主题外观" };
            const mode_desc: nav.Title = if (icons) .{ .en = "Choose whether to use the selected light or dark icon theme or to follow your OS appearance configuration.", .zh = "选择使用所选的浅色图标主题或深色图标主题，或跟随系统外观设置。" } else .{ .en = "Choose whether to use the selected light or dark theme or to follow your OS appearance configuration.", .zh = "选择使用所选的浅色主题或深色主题，或跟随系统外观设置。" };
            if (g.sub().as(.{ .en = "Mode", .zh = "模式" }).select(if (icons) "icon-mode" else "theme-mode", label, mode_desc, &options, @intCast(@backingInt(configured.mode)), "").picked) |i|
                g.change(if (icons) .{ .icon_mode = @fromBackingInt(@intCast(i)) } else .{ .theme_mode = @fromBackingInt(@intCast(i)) });
            g.sub().themeName(icons, .light, configured.light);
            g.sub().themeName(icons, .dark, configured.dark);
        }
    }

    fn themeName(g: Grid, icons: bool, side: ?settings.Appearance, value: ?[]const u8) void {
        const label: nav.Title = if (icons) (if (side) |s| switch (s) {
            .light => .{ .en = "Light Icon Theme", .zh = "浅色图标主题" },
            .dark => .{ .en = "Dark Icon Theme", .zh = "深色图标主题" },
        } else .{ .en = "Icon Theme Name", .zh = "图标主题名称" }) else if (side) |s| switch (s) {
            .light => .{ .en = "Light Theme", .zh = "浅色主题" },
            .dark => .{ .en = "Dark Theme", .zh = "深色主题" },
        } else .{ .en = "Theme Name", .zh = "主题名称" };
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
        const desc: nav.Title = if (icons) (if (side) |s| switch (s) {
            .light => .{ .en = "The icon theme to use when mode is set to light, or when mode is set to system and it is in light mode.", .zh = "模式设为浅色时，或模式设为跟随系统且系统处于浅色模式时使用的图标主题。" },
            .dark => .{ .en = "The icon theme to use when mode is set to dark, or when mode is set to system and it is in dark mode.", .zh = "模式设为深色时，或模式设为跟随系统且系统处于深色模式时使用的图标主题。" },
        } else .{ .en = "The name of your selected icon theme.", .zh = "所选图标主题的名称。" }) else if (side) |s| switch (s) {
            .light => .{ .en = "The theme to use when mode is set to light, or when mode is set to system and it is in light mode.", .zh = "模式设为浅色时，或模式设为跟随系统且系统处于浅色模式时使用的主题。" },
            .dark => .{ .en = "The theme to use when mode is set to dark, or when mode is set to system and it is in dark mode.", .zh = "模式设为深色时，或模式设为跟随系统且系统处于深色模式时使用的主题。" },
        } else .{ .en = "The name of your selected theme.", .zh = "所选主题的名称。" };
        if (g.select(key, label, desc, labels[0..i], picked, value orelse "").picked) |index| {
            const name = if (icons and index == 0) null else labels[index];
            g.change(if (icons) (if (side) |s| (if (s == .light) .{ .icon_light = name } else .{ .icon_dark = name }) else .{ .icon_name = name }) else if (side) |s| (if (s == .light) .{ .theme_light = name.? } else .{ .theme_dark = name.? }) else .{ .theme_name = name.? });
        }
    }

    fn family(g: Grid, target: FontTarget, configured: ?[]const u8, fallback: ?[]const u8, name: nav.Title, desc: nav.Title) void {
        const r = g.row(name, desc, if (configured != null) @tagName(target) else null);
        defer r.box.end();
        if (r.reset) g.chooseFamily(target, null);
        const controls = ui.div(g.c).row().itemsCenter().gap(6).shrink(0);
        defer controls.end();
        const shown = configured orelse fallback orelse tr(g.l, "Default", "默认");
        const width = rows.valueWidth(g.c, shown, g.width);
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
        g.as(.{ .en = "Font Family", .zh = "字体族" }).family(if (interface) .ui else .buffer, face.font.family, if (interface) "Segoe UI" else "Consolas", family_label, if (interface) .{ .en = "Font family for UI elements.", .zh = "界面元素的字体族。" } else .{ .en = "Font family for editor text.", .zh = "编辑器文本的字体族。" });
        const size_label: nav.Title = if (interface) .{ .en = "UI font size", .zh = "界面字号" } else .{ .en = "Buffer font size", .zh = "缓冲区字号" };
        const size_desc: nav.Title = if (interface) .{ .en = "Font size for UI elements.", .zh = "界面元素的字号。" } else .{ .en = "Font size for editor text.", .zh = "编辑器文本的字号。" };
        if (g.as(.{ .en = "Font Size", .zh = "字号" }).number(if (interface) "ui_font_size" else "buffer_font_size", size_label, size_desc, face.size, 6, 96, 1, "{d:.2}", face.size != @as(f32, if (interface) 16 else 15))) |n|
            g.change(if (interface) .{ .ui_font_size = n } else .{ .buffer_font_size = n });
        const weight_label: nav.Title = if (interface) .{ .en = "UI font weight", .zh = "界面字重" } else .{ .en = "Buffer font weight", .zh = "缓冲区字重" };
        const weight_desc: nav.Title = if (interface) .{ .en = "Font weight for UI elements (100-900).", .zh = "界面元素的字重（100-900）。" } else .{ .en = "Font weight for editor text (100-900).", .zh = "编辑器文本的字重（100-900）。" };
        if (g.as(.{ .en = "Font Weight", .zh = "字重" }).number(if (interface) "ui_font_weight" else "buffer_font_weight", weight_label, weight_desc, @floatFromInt(@backingInt(face.weight)), 100, 900, 50, "{d:.0}", false)) |n|
            g.change(if (interface) .{ .ui_font_weight = @intFromFloat(n.?) } else .{ .buffer_font_weight = @intFromFloat(n.?) });
        if (!interface) {
            const heights = [_][]const u8{ tr(g.l, "Comfortable", "宽松"), tr(g.l, "Standard", "标准"), tr(g.l, "Custom", "自定义") };
            if (g.as(.{ .en = "Line Height", .zh = "行高" }).select("buffer_line_height", .{ .en = "Line height", .zh = "行高" }, .{ .en = "Line height for editor text.", .zh = "编辑器文本的行高。" }, &heights, @intCast(@backingInt(a.line_height)), "").picked) |i|
                g.change(if (i == 2) .{ .custom_line_height = face.line_height } else .{ .buffer_line_height = @fromBackingInt(@intCast(i)) });
            if (a.line_height == .custom) {
                if (g.sub().as(.{ .en = "Custom Line Height", .zh = "自定义行高" }).number("custom_line_height", .{ .en = "Custom line height", .zh = "自定义行高" }, .{ .en = "Custom line height value (must be at least 1.0).", .zh = "自定义行高值（至少为 1.0）。" }, face.line_height, 1, 4, 0.05, "{d:.2}", false)) |n|
                    g.change(.{ .custom_line_height = n.? });
            }
        }
        const features: nav.Title = if (interface) .{ .en = "UI font features", .zh = "界面字体特性" } else .{ .en = "Buffer font features", .zh = "缓冲区字体特性" };
        g.as(.{ .en = "Font Features", .zh = "字体特性" }).json(if (interface) "ui_font_features" else "buffer_font_features", features, if (interface) .{ .en = "The OpenType features to enable for rendering in UI elements.", .zh = "在界面元素中渲染时启用的 OpenType 特性。" } else .{ .en = "The OpenType features to enable for rendering in text buffers.", .zh = "在文本缓冲区中渲染时启用的 OpenType 特性。" }, null);
        const fallbacks: nav.Title = if (interface) .{ .en = "UI font fallbacks", .zh = "界面后备字体" } else .{ .en = "Buffer font fallbacks", .zh = "缓冲区后备字体" };
        g.as(.{ .en = "Font Fallbacks", .zh = "后备字体" }).json(if (interface) "ui_font_fallbacks" else "buffer_font_fallbacks", fallbacks, if (interface) .{ .en = "The font fallbacks to use for rendering in the UI.", .zh = "在界面中渲染时使用的后备字体。" } else .{ .en = "The font fallbacks to use for rendering in text buffers.", .zh = "在文本缓冲区中渲染时使用的后备字体。" }, if (face.font.fallbacks.len != 0) std.mem.join(g.c.alloc(), ", ", face.font.fallbacks) catch @panic("appearance: out of memory") else null);
    }

    fn cursor(g: Grid) void {
        const e = g.p.appearance_settings.editor;
        g.enumeration(.multi_cursor_modifier, e.multi_cursor_modifier, .{ .en = "Multi Cursor Modifier", .zh = "多光标修饰键" }, .{ .en = "Modifier key for adding multiple cursors.", .zh = "用于添加多个光标的修饰键。" }, &.{ .{ .en = "Alt", .zh = "Alt" }, .{ .en = "Ctrl", .zh = "Ctrl" } });
        g.toggle(.cursor_blink, .{ .en = "Cursor Blink", .zh = "光标闪烁" }, .{ .en = "Whether the cursor blinks in the editor.", .zh = "编辑器中的光标是否闪烁。" });
        g.toggle(.cursor_animation, .{ .en = "Cursor Animation", .zh = "光标动画" }, .{ .en = "Whether the cursor smoothly animates when moving around the editor.", .zh = "在编辑器中移动时，光标是否平滑地显示动画。" });
        g.enumeration(.cursor_shape, e.cursor_shape, .{ .en = "Cursor Shape", .zh = "光标形状" }, .{ .en = "Cursor shape for the editor.", .zh = "编辑器的光标形状。" }, &.{ .{ .en = "Bar", .zh = "竖线" }, .{ .en = "Block", .zh = "方块" }, .{ .en = "Underline", .zh = "下划线" }, .{ .en = "Hollow", .zh = "空心" } });
        g.enumeration(.hide_mouse, e.hide_mouse, .{ .en = "Hide Mouse", .zh = "隐藏鼠标" }, .{ .en = "When to hide the mouse cursor.", .zh = "何时隐藏鼠标指针。" }, &.{ .{ .en = "Never", .zh = "从不" }, .{ .en = "On Typing", .zh = "输入时" }, .{ .en = "On Typing and Action", .zh = "输入和执行操作时" } });
        g.enumeration(.reduce_motion, e.reduce_motion, .{ .en = "Reduce Motion", .zh = "减少动画" }, .{ .en = "Whether to reduce non-essential motion, such as loading spinners, by rendering them in a static state.", .zh = "是否减少非必要的动画（例如加载动画），改为以静态方式显示。" }, &.{ .{ .en = "Off", .zh = "关" }, .{ .en = "On", .zh = "开" } });
    }

    fn highlight(g: Grid) void {
        const e = g.p.appearance_settings.editor;
        if (g.number("unnecessary_code_fade", .{ .en = "Unnecessary Code Fade", .zh = "淡化无用代码" }, .{ .en = "How much to fade out unused code (0.0 - 0.9).", .zh = "淡化未使用代码的程度（0.0 - 0.9）。" }, e.unnecessary_code_fade, 0, 0.9, 0.05, "{d:.2}", false)) |n|
            g.change(.{ .unnecessary_code_fade = n.? });
        g.enumeration(.current_line_highlight, e.current_line_highlight, .{ .en = "Current Line Highlight", .zh = "当前行高亮" }, .{ .en = "How to highlight the current line.", .zh = "当前行的高亮方式。" }, &.{ .{ .en = "None", .zh = "无" }, .{ .en = "Gutter", .zh = "装订线" }, .{ .en = "Line", .zh = "文本区" }, .{ .en = "All", .zh = "全部" } });
        g.toggle(.selection_highlight, .{ .en = "Selection Highlight", .zh = "选中内容高亮" }, .{ .en = "Highlight all occurrences of selected text.", .zh = "高亮所选文本的所有出现位置。" });
        g.toggle(.rounded_selection, .{ .en = "Rounded Selection", .zh = "圆角选区" }, .{ .en = "Whether the text selection should have rounded corners.", .zh = "文本选区是否使用圆角。" });
        if (g.number("minimum_contrast_for_highlights", .{ .en = "Minimum Contrast For Highlights", .zh = "高亮的最低对比度" }, .{ .en = "The minimum APCA perceptual contrast to maintain when rendering text over highlight backgrounds.", .zh = "在高亮背景上渲染文本时保持的最低 APCA 感知对比度。" }, e.minimum_contrast_for_highlights, 0, 106, 1, "{d:.1}", false)) |n|
            g.change(.{ .minimum_contrast_for_highlights = n.? });
    }
};
