//! SettingsWindow's category tree. Titles and section order follow the reference settings data.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;

pub const Section = enum {
    general,
    appearance,
    keymap,
    editor,
    languages_tools,
    search_files,
    window_layout,
    panels,
    debugger,
    terminal,
    version_control,
    agent_chat,
    partners,
    services,
    network,
    developer,
};

pub const Title = struct {
    en: []const u8,
    zh: []const u8,

    pub fn text(self: Title, locale: Locale) []const u8 {
        return if (locale == .en) self.en else self.zh;
    }

    fn matches(self: Title, word: []const u8) bool {
        return std.ascii.findIgnoreCase(self.en, word) != null or std.mem.find(u8, self.zh, word) != null;
    }
};

pub const Content = enum {
    unavailable,
    general,
    general_settings,
    general_security,
    general_recovery,
    general_profiles,
    general_update,
    appearance,
    language,
    buffer_font,
    ui_font,
    markdown_font,
    text_rendering,
    cursor,
    highlighting,
    guides,
    theme,
    keymap,
    keybindings,
    base_keymap,
    /// The whole editor page; a topic index selects one generated group.
    editor,
    languages_tools,
    search_files,
    window_layout,
    panels,
    debugger,
    version_control,
    agent_chat,
    partners,
    services,
    terminal,
    terminal_environment,
    terminal_font,
    terminal_display,
    terminal_behavior,
    terminal_layout,
    terminal_advanced,
    terminal_toolbar,
    terminal_scrollbar,
    logs,
};

const Topic = struct {
    title: Title,
    content: Content = .unavailable,
    /// Actual control labels, indexed for discovery in both locales.
    terms: Title = .{ .en = "", .zh = "" },
};

const Category = struct {
    content: Content = .unavailable,
    title: Title,
    topics: []const Topic = &.{},
    terms: Title = .{ .en = "", .zh = "" },
};

const categories = std.EnumArray(Section, Category).init(.{
    .general = .{ .title = title("General", "常规"), .content = .general, .topics = &.{
        .{ .title = title("General Settings", "常规设置"), .content = .general_settings, .terms = title("accessible close window native path prompts private files redact open behavior reveal Log Level logs.level next launch Debug Info", "无障碍 关闭 窗口 系统路径 对话框 私密文件 默认打开方式 日志级别 下次启动") },
        .{ .title = title("Security", "安全"), .content = .general_security, .terms = title("trust projects restricted", "信任项目 受限") },
        .{ .title = title("Workspace Restoration", "工作区恢复"), .content = .general_recovery, .terms = title("restore unsaved buffers startup", "恢复未保存的缓冲区 启动时恢复") },
        .{ .title = title("Scoped Settings", "作用域设置"), .content = .general_profiles, .terms = title("settings profiles", "设置配置文件") },
        .{ .title = title("Auto Update", "自动更新"), .content = .general_update },
    } },
    .appearance = .{ .title = title("Appearance", "外观"), .content = .appearance, .topics = &.{
        .{ .title = title("Language", "语言"), .content = .language, .terms = title("Interface Language English", "界面语言 简体中文") },
        .{ .title = title("Theme", "主题"), .content = .theme, .terms = title("theme mode name icon theme light dark", "主题模式 主题名称 图标主题 浅色 深色") },
        .{ .title = title("Buffer Font", "缓冲区字体"), .content = .buffer_font, .terms = title("editor text font family weight size line height features fallbacks", "编辑器 文本 字体族 字号 字重 行高 字体特性 后备字体") },
        .{ .title = title("UI Font", "界面字体"), .content = .ui_font, .terms = title("interface typeface font family weight size", "界面 字体族 字号 字重") },
        .{ .title = title("Markdown Preview Font", "Markdown 预览字体"), .content = .markdown_font, .terms = title("markdown code font size family", "代码字体族 字号") },
        .{ .title = title("Text Rendering", "文本渲染"), .content = .text_rendering },
        .{ .title = title("Cursor", "光标"), .content = .cursor, .terms = title("multi cursor modifier blink animation shape hide mouse motion", "多光标 闪烁 动画 形状 隐藏鼠标 减少动画") },
        .{ .title = title("Highlighting", "高亮"), .content = .highlighting, .terms = title("fade unnecessary code current line selection contrast", "淡化无用代码 当前行 选区 对比度") },
        .{ .title = title("Guides", "参考线"), .content = .guides, .terms = title("wrap guides rulers", "换行参考线 垂直标尺") },
    } },
    .keymap = .{ .title = title("Keymap", "键位映射"), .content = .keymap, .topics = &.{
        .{ .title = title("Keybindings", "快捷键"), .content = .keybindings },
        .{ .title = title("Base Keymap", "基础键位映射"), .content = .base_keymap },
    } },
    .editor = .{ .title = title("Editor", "编辑器"), .content = .editor, .topics = &editor_topics },
    .languages_tools = .{ .title = title("Languages & Tools", "语言和工具"), .content = .languages_tools, .topics = &language_tools_topics },
    .search_files = .{ .title = title("Search & Files", "搜索和文件"), .content = .search_files, .topics = &search_files_topics },
    .window_layout = .{ .title = title("Window & Layout", "窗口和布局"), .content = .window_layout, .topics = &window_layout_topics },
    .panels = .{ .title = title("Panels", "面板"), .content = .panels, .topics = &panels_topics },
    .debugger = .{ .title = title("Debugger", "调试器"), .content = .debugger, .topics = &.{.{ .title = title("General", "常规"), .content = .debugger }} },
    .terminal = .{ .title = title("Terminal", "终端"), .content = .terminal, .topics = &.{
        .{ .title = title("Environment", "环境"), .content = .terminal_environment, .terms = title("Shell System Default cmd PowerShell working directory environment variables detect virtual environment JSON", "Shell 跟随系统 系统默认 工作目录 环境变量 检测虚拟环境 JSON") },
        .{
            .title = title("Font", "字体"),
            .content = .terminal_font,
            .terms = title("font size family fallback weight font features reset", "字号 字体族 后备字体 字重 字体特性 重置"),
        },
        .{ .title = title("Display Settings", "显示设置"), .content = .terminal_display, .terms = title("line height cursor shape blinking alternate scroll minimum contrast", "行高 光标形状 光标闪烁 备用滚动 最低对比度") },
        .{ .title = title("Behavior Settings", "行为设置"), .content = .terminal_behavior, .terms = title("option alt meta copy on select selection open links mouse mode bell", "Option Alt Meta 选中即复制 选区 鼠标模式 链接 响铃") },
        .{ .title = title("Layout Settings", "布局设置"), .content = .terminal_layout, .terms = title("default width default height dock position", "默认宽度 默认高度 停靠位置") },
        .{ .title = title("Advanced Settings", "高级设置"), .content = .terminal_advanced, .terms = title("max scroll history lines scroll multiplier", "最大回滚历史行数 滚动倍数") },
        .{ .title = title("Toolbar", "工具栏"), .content = .terminal_toolbar, .terms = title("breadcrumbs", "面包屑导航") },
        .{ .title = title("Scrollbar", "滚动条"), .content = .terminal_scrollbar, .terms = title("show scrollbar", "显示滚动条") },
    } },
    .version_control = .{ .title = title("Version Control", "版本控制"), .content = .version_control, .topics = &version_control_topics },
    .agent_chat = .{ .title = title("Agent Chat", "智能体对话"), .content = .agent_chat, .topics = &agent_chat_topics },
    .partners = .{ .title = title("Coding Partners", "编码搭档"), .content = .partners, .terms = title("Pi Oh My Pi OMP DeepSeek Harness DSH default engine model providers", "默认引擎 模型服务商") },
    .services = .{ .title = title("Model Services", "模型服务"), .content = .services, .terms = title("providers API keys endpoints models", "服务商 API 密钥 线路 模型") },
    .network = .{ .title = title("Network", "网络"), .topics = &.{topic("Network", "网络")} },
    .developer = .{ .title = title("Developer", "开发者"), .topics = &.{
        topic("Instrumentation", "性能检测"),
        .{ .title = title("Logs", "日志"), .content = .logs, .terms = title("logging log viewer recent records refresh search issues trace copy open folder panic diagnostics", "日志查看器 最近记录 刷新 搜索 仅显示问题 跟踪 复制 打开文件夹 崩溃 诊断") },
    } },
});

const disclosures = blk: {
    var names: [std.meta.tags(Section).len][2]Title = undefined;
    for (std.meta.tags(Section), 0..) |section, i| {
        const label = categories.get(section).title;
        names[i] = .{ title("Expand " ++ label.en, "展开 " ++ label.zh), title("Collapse " ++ label.en, "折叠 " ++ label.zh) };
    }
    break :blk names;
};

const editor_topics = blk: {
    const groups = @import("autocode_settings_contract").editor.groups;
    var items: [groups.len]Topic = undefined;
    for (groups, &items) |group, *item| item.* = .{ .title = title(group.en, group.zh), .content = .editor };
    break :blk items;
};

const E = @import("autocode_settings_contract").editor;
const language_tools_topics = blk: {
    var items: [E.language_tools.groups.len]Topic = undefined;
    for (E.language_tools.groups, &items) |group, *item| item.* = .{ .title = title(group.en, group.zh), .content = .languages_tools };
    break :blk items;
};

const search_files_topics = blk: {
    var items: [E.search_files.groups.len]Topic = undefined;
    for (E.search_files.groups, &items) |group, *item| item.* = .{ .title = title(group.en, group.zh), .content = .search_files };
    break :blk items;
};

const window_layout_topics = blk: {
    var items: [E.window_layout.groups.len]Topic = undefined;
    for (E.window_layout.groups, &items) |group, *item| item.* = .{ .title = title(group.en, group.zh), .content = .window_layout };
    break :blk items;
};

const panels_topics = blk: {
    var items: [E.panels.groups.len]Topic = undefined;
    for (E.panels.groups, &items) |group, *item| item.* = .{ .title = title(group.en, group.zh), .content = .panels };
    break :blk items;
};

const version_control_topics = blk: {
    var items: [E.version_control.groups.len]Topic = undefined;
    for (E.version_control.groups, &items) |group, *item| item.* = .{ .title = title(group.en, group.zh), .content = .version_control };
    break :blk items;
};

const agent_chat_topics = blk: {
    var items: [E.agent_chat.groups.len]Topic = undefined;
    for (E.agent_chat.groups, &items) |group, *item| item.* = .{ .title = title(group.en, group.zh), .content = .agent_chat };
    break :blk items;
};

fn title(en: []const u8, zh: []const u8) Title {
    return .{ .en = en, .zh = zh };
}

fn topic(en: []const u8, zh: []const u8) Topic {
    return .{ .title = title(en, zh) };
}
pub const Entry = struct {
    section: Section,
    topic_index: ?usize = null,

    pub fn label(self: Entry, locale: Locale) []const u8 {
        const category = categories.get(self.section);
        return (if (self.topic_index) |index| category.topics[index].title else category.title).text(locale);
    }

    pub fn content(self: Entry) Content {
        const category = categories.get(self.section);
        return if (self.topic_index) |index| category.topics[index].content else category.content;
    }

    pub fn identity(self: Entry) usize {
        return 256 * @as(usize, @backingInt(self.section)) + if (self.topic_index) |index| index + 1 else 0;
    }

    fn matches(self: Entry, query: []const u8) bool {
        const category = categories.get(self.section);
        const child = if (self.topic_index) |index| category.topics[index] else null;
        var words = std.mem.tokenizeAny(u8, query, " \t\r\n");
        while (words.next()) |word| {
            if (category.title.matches(word) or category.terms.matches(word)) continue;
            if (child) |item| if (item.title.matches(word) or item.terms.matches(word)) continue;
            if (self.section == .languages_tools and languageToolFieldMatches(self.topic_index, word)) continue;
            if (self.section == .search_files and searchFilesFieldMatches(self.topic_index, word)) continue;
            if (self.section == .window_layout and windowLayoutFieldMatches(self.topic_index, word)) continue;
            if (self.section == .version_control and versionControlFieldMatches(self.topic_index, word)) continue;
            if (self.section == .agent_chat and agentChatFieldMatches(self.topic_index, word)) continue;
            if (self.section == .debugger and debuggerFieldMatches(word)) continue;
            return false;
        }
        return true;
    }
};

fn languageToolFieldMatches(group: ?usize, word: []const u8) bool {
    for (E.fields, 0..) |f, i| {
        if (E.search_files.groupIndex(&f) != null or E.window_layout.groupIndex(&f) != null or E.panels.groupIndex(&f) != null or E.debugger.inGroup(&f) or E.version_control.groupIndex(&f) != null or E.agent_chat.groupIndex(&f) != null) continue;
        if (f.group < E.groups.len and i != @backingInt(E.Id.debuggers)) continue;
        if (group) |g| if (!E.language_tools.inGroup(@fromBackingInt(@intCast(i)), g)) continue;
        if (title(f.title.en, f.title.zh).matches(word) or title(f.path, "").matches(word)) return true;
    }
    return false;
}

fn searchFilesFieldMatches(topic_index: ?usize, word: []const u8) bool {
    for (&E.search_files.fields) |*f| {
        const index = E.search_files.groupIndex(f).?;
        if (topic_index) |selected| if (selected != index) continue;
        if (title(f.title.en, f.title.zh).matches(word) or title(f.path, "").matches(word)) return true;
    }
    return false;
}

fn windowLayoutFieldMatches(topic_index: ?usize, word: []const u8) bool {
    for (&E.window_layout.fields) |*f| {
        if (topic_index) |selected| if (selected != E.window_layout.groupIndex(f).?) continue;
        if (title(f.title.en, f.title.zh).matches(word) or title(f.path, "").matches(word)) return true;
    }
    return false;
}

fn panelsFieldMatches(topic_index: ?usize, word: []const u8) bool {
    if (topic_index == null or topic_index == @backingInt(E.panels.Group.terminal)) {
        if (title("Terminal Dock terminal.dock", "终端停靠位置").matches(word)) return true;
    }
    for (&E.panels.fields) |*f| {
        if (topic_index) |selected| if (selected != E.panels.groupIndex(f).?) continue;
        if (title(f.title.en, f.title.zh).matches(word) or title(f.path, "").matches(word)) return true;
    }
    return false;
}

fn debuggerFieldMatches(word: []const u8) bool {
    for (&E.debugger.fields) |*f| {
        if (title(f.title.en, f.title.zh).matches(word) or title(f.path, "").matches(word)) return true;
    }
    return false;
}

fn versionControlFieldMatches(topic_index: ?usize, word: []const u8) bool {
    const version = @import("autocode_settings_contract").editor.version_control;
    for (&version.fields) |*f| {
        if (topic_index) |selected| if (version.groupIndex(f).? != selected) continue;
        if (title(f.title.en, f.title.zh).matches(word) or title(f.path, "").matches(word)) return true;
    }
    return false;
}

fn agentChatFieldMatches(topic_index: ?usize, word: []const u8) bool {
    for (&E.agent_chat.fields) |*f| {
        if (topic_index) |selected| if (E.agent_chat.groupIndex(f).? != selected) continue;
        if (title(f.title.en, f.title.zh).matches(word) or title(f.path, "").matches(word)) return true;
    }
    return false;
}

const entry_count = blk: {
    var count: usize = 0;
    for (std.meta.tags(Section)) |section| count += 1 + categories.get(section).topics.len;
    break :blk count;
};

pub const Selection = struct { entry: Entry, focus_content: bool };

pub const Result = struct {
    selection: ?Selection = null,
    focus: ?ui.Id = null,
    focused: bool = false,
    toggle_focus: bool = false,
};

pub const State = struct {
    expanded: std.EnumSet(Section) = .empty,
    /// Explicit navigation reveals its target; normal redraws leave manual scroll alone.
    reveal: bool = true,
    reveal_offset: ?usize = null,
    reset_scroll: bool = false,

    pub fn draw(self: *State, c: *ui.Context, locale: Locale, selected: Entry, query: *ui.EditBuffer, width: f32, height: f32) Result {
        const th = c.theme;
        const m = th.controls;
        const line = c.text.lineHeight(.{ .size = th.font_size });
        const row_h = @max(line, m.icon_size) + 2 * m.button_pad_y;
        const search_h = line + 2 * m.gap;
        const footer_h = 24;
        const padding = 10;
        const nav = ui.div(c).w(width).hFull().p(padding).shrink(0).clip()
            .bg(th.panel_background orelse th.surface);
        defer nav.end();

        const keyboard = c.input.preedit == null and c.input.ime_commit == null;
        const search = locale.text(.settings_search);
        var search_id: ui.Id = undefined;
        const filter = blk: {
            const box = ui.div(c).row().wFull().h(search_h).shrink(0).itemsCenter().gap(4).px(6)
                .rounded(th.radius).border(th.border, m.stroke).bg(th.content_background orelse th.background);
            defer box.end();
            if (width >= 176) ui.icon(c, .search, null);
            const field = ui.div(c).w(0).grow(1);
            const input = ui.textField(c, search, query, .{
                .key = "settings-search",
                .placeholder = search,
                .inset = true,
                .report_navigation = true,
            });
            search_id = c.preferredFocusWithin(field.id()).?;
            field.end();
            if (query.text().len != 0 and ui.iconButton(c, "clear-search", title("Clear settings search", "清除设置搜索").text(locale), .close, .{ .size = @min(24, search_h) }).clicked) {
                query.setText("") catch @panic("settings search: could not clear query");
                self.reset_scroll = true;
                c.setFocus(search_id);
            }
            break :blk input;
        };
        if (filter.changed) self.reset_scroll = true;
        // Do not toggle focus behind an active select or dialog (the toolkit scopes the last Tab order).
        const focus_search = keyboard and c.input.keyPressed(.f, .{ .ctrl = true });
        const focus_toggle = keyboard and c.input.keyPressed(.e, .{ .ctrl = true, .shift = true });
        const shortcuts = (focus_search or focus_toggle) and std.mem.findScalar(ui.Id, c.focus_order.items, search_id) != null;
        if (shortcuts and focus_search) c.setFocus(search_id);
        const toggle_focus = shortcuts and focus_toggle;
        const needle = std.mem.trim(u8, query.text(), " \t\r\n");
        const filtering = needle.len != 0;
        const visible_h = @max(0, height - 2 * padding - search_h - footer_h - m.stroke - 2 * m.inset);
        ui.div(c).h(m.inset).end();
        const area = ui.scrollArea(c, "settings-navigation", visible_h);
        c.node(area.viewport.index).name = title("Settings Navigation", "设置导航").text(locale);
        c.node(area.viewport.index).semantic = .list;
        var entries: [entry_count]Row = undefined;
        var count: usize = 0;
        var focused: ?usize = null;
        var current: ?usize = null;
        var result: Result = .{ .focus = search_id };
        for (std.meta.tags(Section)) |section| {
            const root: Entry = .{ .section = section };
            const topics = categories.get(section).topics;
            const root_matches = !filtering or root.matches(needle);
            if (!root_matches) {
                for (0..topics.len) |index| {
                    const child: Entry = .{ .section = section, .topic_index = index };
                    if (child.matches(needle)) break;
                } else continue;
            }
            const open = filtering or self.expanded.contains(section);
            entries[count] = drawRow(c, locale, root, selected, row_h, topics.len != 0 and !filtering, open);
            count += 1;
            if (!open) continue;
            for (0..topics.len) |index| {
                const child: Entry = .{ .section = section, .topic_index = index };
                if (filtering and !child.matches(needle)) continue;
                entries[count] = drawRow(c, locale, child, selected, row_h, false, false);
                count += 1;
            }
        }
        if (count == 0) ui.text(c, title("No matching settings.", "没有匹配的设置。").text(locale), .{ .color = th.muted, .wrap = true });
        for (entries[0..count], 0..) |row, index| {
            if (c.focus == row.id) focused = index;
            if (row.entry.section == selected.section and (row.entry.topic_index == null or row.entry.topic_index == selected.topic_index)) current = index;
            if (row.disclose) {
                self.expanded.toggle(row.entry.section);
                c.setFocus(row.id);
                focused = index;
                self.reveal_offset = index;
                if (!self.expanded.contains(row.entry.section) and row.entry.section == selected.section and selected.topic_index != null)
                    result.selection = .{ .entry = row.entry, .focus_content = false };
            } else if (row.activate and (keyboard or c.input.released)) {
                result.selection = .{ .entry = row.entry, .focus_content = true };
            }
        }
        if (self.reset_scroll) {
            area.scrollBy(-c.scrollOffset(area.viewport.id()).y);
            self.reset_scroll = false;
            self.reveal_offset = null;
        }
        if (self.reveal) {
            self.reveal_offset = current;
            self.reveal = false;
        }
        const focus_search_result = count != 0 and (filter.submitted or filter.navigation != null);
        if (focus_search_result) {
            const next = if (filter.navigation == .up) count - 1 else 0;
            const root = entries[next].entry;
            const target = if (next == 0 and !root.matches(needle) and count > 1) 1 else next;
            c.setFocus(entries[target].id);
            self.reveal_offset = target;
            result.selection = .{ .entry = entries[target].entry, .focus_content = filter.submitted };
        } else if (focused) |index| {
            const next = if (!keyboard or result.selection != null) null else self.navigate(c, entries[0..count], index, filtering);
            if (next) |at| {
                c.setFocus(entries[at].id);
                self.reveal_offset = at;
                result.selection = .{ .entry = entries[at].entry, .focus_content = false };
            } else if (c.input.keyPressed(.tab, .{}) or c.input.keyPressed(.tab, .{ .shift = true })) {
                self.reveal_offset = index;
            }
        }
        // Row IDs enter the current tree only after drawing the list.
        const from_nav = c.focusWithin(nav.id());
        if (toggle_focus and !from_nav) {
            if (current) |index| {
                c.setFocus(entries[index].id);
                self.reveal_offset = index;
            } else c.setFocus(search_id);
        }
        if (self.reveal_offset) |index| {
            if (index < count and visible_h > 0) {
                const top = row_h * @as(f32, @floatFromInt(index));
                const offset = c.scrollOffset(area.viewport.id()).y;
                const next = if (top < offset or visible_h <= row_h) top else @max(offset, top + row_h - visible_h);
                area.scrollBy(next - offset);
                // A new viewport/filter has not yet established its scroll bounds.
                if (@abs(c.scrollOffset(area.viewport.id()).y - next) < 0.5) self.reveal_offset = null;
            } else self.reveal_offset = null;
        }
        area.end();
        ui.div(c).h(m.inset).end();
        ui.divider(c);
        result.focused = c.focusWithin(nav.id());
        result.toggle_focus = toggle_focus and from_nav;
        const hint = ui.div(c).row().wFull().h(footer_h).shrink(0).itemsCenter().gap(6).clip();
        defer hint.end();
        ui.text(c, "Ctrl-Shift-E", .{ .mono = true, .size = 10, .color = th.muted });
        ui.text(c, locale.text(if (result.focused) .settings_focus_content else .settings_focus_nav), .{ .size = 11, .color = th.muted, .truncate = true });
        return result;
    }

    fn navigate(self: *State, c: *ui.Context, rows: []const Row, at: usize, filtering: bool) ?usize {
        const entry = rows[at].entry;
        if (c.input.keyPressed(.home, .{})) return 0;
        if (c.input.keyPressed(.end, .{})) return rows.len - 1;
        if (c.input.keyPressed(.up, .{})) return at -| 1;
        if (c.input.keyPressed(.down, .{})) return @min(at + 1, rows.len - 1);
        if (c.input.keyPressed(.left, .{})) {
            if (entry.topic_index != null) {
                var parent = at - 1;
                while (rows[parent].entry.topic_index != null) parent -= 1;
                return parent;
            }
            if (!filtering and self.expanded.contains(entry.section)) {
                self.expanded.remove(entry.section);
                c.changed = true;
                return at;
            }
        }
        if (c.input.keyPressed(.right, .{}) and entry.topic_index == null) {
            if (!filtering and !self.expanded.contains(entry.section) and categories.get(entry.section).topics.len != 0) {
                self.expanded.insert(entry.section);
                c.changed = true;
                return at;
            }
            if (at + 1 < rows.len and rows[at + 1].entry.section == entry.section) return at + 1;
        }
        return null;
    }
};

const Row = struct { entry: Entry, id: ui.Id, disclose: bool, activate: bool };

fn drawRow(c: *ui.Context, locale: Locale, entry: Entry, selected: Entry, height: f32, expandable: bool, expanded: bool) Row {
    const th = c.theme;
    const m = th.controls;
    const label = entry.label(locale);
    c.keyInt(entry.identity());
    const row = ui.div(c).row().wFull().h(height).shrink(0).px(m.inset).gap(m.inset).itemsCenter().rounded(th.radius).clip();
    defer row.end();
    const hit = row.interact(.{ .name = label });
    const active = entry.section == selected.section and entry.topic_index == selected.topic_index;
    c.node(row.index).semantic = .{ .button = .{ .selected = active } };
    if (active or hit.pressed) _ = row.bg(th.surface_pressed) else if (hit.hovered) _ = row.bg(th.surface_hover);
    if (hit.focused) _ = row.border(th.focus, m.focus_width);
    var disclose = false;
    if (entry.topic_index == null and categories.get(entry.section).topics.len != 0) {
        const arrow = ui.div(c).size(height, height).shrink(0).center();
        if (expandable) {
            const name = disclosures[@backingInt(entry.section)][@intFromBool(expanded)].text(locale);
            disclose = arrow.interact(.{ .name = name, .focusable = false }).clicked;
            c.node(arrow.index).semantic = .{ .button = .{} };
        }
        ui.icon(c, if (expanded) .chevron_down else .chevron_right, null);
        arrow.end();
    } else {
        ui.div(c).w(if (entry.topic_index != null) height + m.gap else height).shrink(0).end();
    }
    ui.text(c, label, .{ .truncate = true });
    return .{ .entry = entry, .id = hit.id, .disclose = disclose, .activate = hit.clicked };
}

test "Search & Files terms are indexed under their own topics" {
    const scan: Entry = .{ .section = .search_files, .topic_index = 2 };
    try std.testing.expect(scan.matches("文件扫描排除项") and !scan.matches("search.center_on_match"));
}

test "Debugger settings are indexed by title and JSON path under General" {
    const general: Entry = .{ .section = .debugger, .topic_index = 0 };
    try std.testing.expectEqual(Content.debugger, general.content());
    try std.testing.expect(general.matches("Debugger General debugger.timeout"));
    try std.testing.expect(general.matches("格式化 DAP 日志消息"));
    try std.testing.expect(!(Entry{ .section = .languages_tools }).matches("debugger.timeout"));
}
