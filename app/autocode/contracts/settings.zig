//! Borrowed workbench settings values. No configuration loading or extension management.
const std = @import("std");
const Color = @import("zigui_ui").Color;
const ui = @import("zigui_ui");

/// An evaluated byte range and its syntax scope; shared with the highlighter.
pub const HighlightSpan = @import("autocode_highlight_span").Span;

/// The system or resolved theme appearance, supplied by the host.
pub const Appearance = enum { light, dark };

/// A borrowed name from the theme catalog, or restoration of the startup selection.
pub const ThemeChoice = union(enum) { configured, named: []const u8 };

/// Display metadata. Names identify themes within one immutable snapshot.
pub const ThemeInfo = struct {
    name: []const u8,
    appearance: Appearance,
    package_id: ?[]const u8 = null,
    overrides_package: bool = false,
};

/// Built-in defaults for appearance shortcuts.
pub const light_theme_name = "autocode Light";
pub const dark_theme_name = "autocode Dark";

pub const Typeface = struct {
    font: ui.text_system.Font = .{},
    size: f32 = 15,
    weight: ui.text_system.Weight = .regular,
    line_height: f32 = 1.618,
};

pub const EditorAppearance = struct {
    pub const MultiCursor = enum { alt, ctrl_or_cmd };
    pub const CursorShape = enum { bar, block, underline, hollow };
    pub const HideMouse = enum { never, on_typing, on_typing_and_action };
    pub const LineHighlight = enum { none, gutter, line, all };

    multi_cursor_modifier: MultiCursor = .alt,
    cursor_blink: bool = true,
    cursor_animation: bool = false,
    cursor_shape: CursorShape = .bar,
    hide_mouse: HideMouse = .on_typing_and_action,
    reduce_motion: bool = false,
    unnecessary_code_fade: f32 = 0.3,
    current_line_highlight: LineHighlight = .all,
    selection_highlight: bool = true,
    rounded_selection: bool = true,
    minimum_contrast_for_highlights: f32 = 45,
    show_wrap_guides: bool = true,
    wrap_guides: []const u16 = &.{},
};

pub const AppearanceSettings = struct {
    pub const Mode = enum { system, light, dark };
    pub const Variant = enum { fixed, dynamic };
    pub const Language = enum { en, zh_cn };
    pub const LineHeight = enum { comfortable, standard, custom };
    pub const Rendering = enum { platform_default, subpixel, grayscale };
    pub const ThemeSelection = struct {
        variant: Variant = .dynamic,
        mode: Mode = .system,
        light: ?[]const u8 = null,
        dark: ?[]const u8 = null,
        fixed: ?[]const u8 = null,
    };
    pub const Change = union(enum) {
        ui_language: ?Language,
        theme_variant: ThemeSelection,
        theme_name: []const u8,
        theme_mode: Mode,
        theme_light: []const u8,
        theme_dark: []const u8,
        icon_variant: ThemeSelection,
        icon_name: ?[]const u8,
        icon_mode: Mode,
        icon_light: ?[]const u8,
        icon_dark: ?[]const u8,
        buffer_font_family: ?[]const u8,
        buffer_font_size: ?f32,
        buffer_font_weight: u16,
        buffer_line_height: LineHeight,
        custom_line_height: f32,
        ui_font_family: ?[]const u8,
        ui_font_size: ?f32,
        ui_font_weight: u16,
        markdown_font_family: ?[]const u8,
        markdown_code_font_family: ?[]const u8,
        markdown_font_size: ?f32,
        text_rendering_mode: Rendering,
        multi_cursor_modifier: EditorAppearance.MultiCursor,
        cursor_blink: bool,
        cursor_animation: bool,
        cursor_shape: EditorAppearance.CursorShape,
        hide_mouse: EditorAppearance.HideMouse,
        reduce_motion: bool,
        unnecessary_code_fade: f32,
        current_line_highlight: EditorAppearance.LineHighlight,
        selection_highlight: bool,
        rounded_selection: bool,
        minimum_contrast_for_highlights: f32,
        show_wrap_guides: bool,
    };

    language: ?Language = null,
    ui: Typeface = .{ .size = 16 },
    buffer: Typeface = .{},
    line_height: LineHeight = .comfortable,
    markdown_family: ?[]const u8 = null,
    markdown_code_family: ?[]const u8 = null,
    markdown_size: ?f32 = null,
    markdown_font_fallbacks: ?[]const []const u8 = null,
    rendering: Rendering = .platform_default,
    editor: EditorAppearance = .{},
};

/// General user settings. Lists and names borrow the active snapshot.
pub const General = struct {
    pub const LogLevel = @import("zigui_base").log.Level;
    pub const CloseEmpty = enum { keep_window_open, platform_default, close_window };
    pub const LastWindow = enum { platform_default, quit_app };
    pub const Open = enum { existing_window, new_window };
    pub const Restore = enum { last_session, last_workspace, empty_tab, launchpad };
    pub const Change = union(enum) {
        log_level: LogLevel,
        log_visible: bool,
        accessible_mode: bool,
        when_closing_with_no_tabs: CloseEmpty,
        on_last_window_closed: LastWindow,
        use_system_path_prompts: bool,
        use_system_prompts: bool,
        redact_private_values: bool,
        cli_default_open_behavior: Open,
        reveal_if_open: bool,
        default_open_behavior: Open,
        trust_all_worktrees: bool,
        restore_unsaved_buffers: bool,
        restore_on_startup: Restore,
        auto_update: bool,
    };
    log_level: LogLevel = .info,
    log_visible: bool = false,

    accessible_mode: bool = false,
    when_closing_with_no_tabs: CloseEmpty = .keep_window_open,
    on_last_window_closed: LastWindow = .platform_default,
    use_system_path_prompts: bool = true,
    use_system_prompts: bool = true,
    redact_private_values: bool = false,
    private_files: []const []const u8 = &.{ "**/.env*", "**/*.pem", "**/*.key", "**/*.cert", "**/*.crt", "**/secrets.yml" },
    cli_default_open_behavior: Open = .existing_window,
    reveal_if_open: bool = false,
    default_open_behavior: Open = .existing_window,
    trust_all_worktrees: bool = false,
    restore_unsaved_buffers: bool = true,
    restore_on_startup: Restore = .last_session,
    auto_update: bool = true,
};

/// Windows base shortcut scheme. JSON names match the reference, except Zed is displayed
/// and saved as autocode; both spellings load.
pub const BaseKeymap = enum {
    autocode,
    vscode,
    jetbrains,
    sublime_text,
    atom,
    textmate,
    emacs,
    cursor,
    none,

    pub const names = [_][]const u8{
        "autocode", "VSCode", "JetBrains", "Sublime Text", "Atom", "TextMate", "Emacs",
        "Cursor",   "None",
    };

    pub fn name(self: BaseKeymap) []const u8 {
        return names[@backingInt(self)];
    }

    pub fn parse(value: []const u8) ?BaseKeymap {
        if (std.ascii.eqlIgnoreCase(value, "Zed")) return .autocode;
        if (std.ascii.eqlIgnoreCase(value, "SublimeText")) return .sublime_text;
        for (names, 0..) |label, i| {
            if (std.ascii.eqlIgnoreCase(value, label)) return @fromBackingInt(@intCast(i));
        }
        return null;
    }
};

/// An exact-context override. A changed sequence removes its previous identity atomically.
pub const KeymapEdit = struct {
    keys: []const u8,
    action: ?[]const u8,
    context: []const u8 = "",
    use_key_equivalents: bool = false,
    previous_keys: ?[]const u8 = null,
};

pub const Shortcut = @import("shortcut.zig");
/// Editor page metadata and effective values, including per-language overrides.
pub const editor = @import("editor_settings.zig");

/// An action identifier and its optional, borrowed read-only JSON input.
pub const Action = struct {
    name: []const u8,
    input: ?std.json.Value = null,
};

/// An effective binding. Empty context means global; other contexts are unevaluated predicates.
pub const Binding = struct {
    context: []const u8,
    keystrokes: []const u8,
    action: Action,
    use_key_equivalents: bool,
    source: enum { default, base, user } = .default,
};

/// Default workbench shortcuts shared by startup, settings storage, and the shell.
pub const default_keymap: []const Binding = &.{
    defaultBinding("ctrl-,", "workspace::OpenSettings"),
    defaultBinding("ctrl-k ctrl-s", "command_palette::OpenKeymap"),
    defaultBinding("ctrl-k ctrl-t", "theme_selector::Toggle"),
    defaultBinding("ctrl-shift-x", "extensions::Open"),
    defaultBinding("ctrl-q", "workspace::Quit"),
    defaultBinding("ctrl-o", "workspace::Open"),
    defaultBinding("ctrl-k ctrl-o", "workspace::OpenFolder"),
    defaultBinding("ctrl-r", "workspace::OpenRecent"),
    defaultBinding("ctrl-w", "pane::CloseActiveItem"),
    defaultBinding("ctrl-shift-w", "workspace::CloseWindow"),
    defaultBinding("ctrl-shift-s", "workspace::SaveAs"),
    defaultBinding("ctrl-f", "buffer_search::Deploy"),
    defaultBinding("ctrl-shift-f", "project_search::Deploy"),
    defaultBinding("ctrl-shift-e", "project_panel::ToggleFocus"),
    defaultBinding("ctrl-b", "workspace::ToggleLeftDock"),
    defaultBinding("alt-left", "workspace::GoBack"),
    defaultBinding("alt-right", "workspace::GoForward"),
    defaultBinding("f1", "command_palette::Toggle"),
    defaultBinding("ctrl-shift-p", "command_palette::Toggle"),
    defaultBinding("ctrl-p", "workspace::OpenFile"),
    defaultBinding("ctrl-e", "workspace::OpenFile"),
    defaultBinding("ctrl-g", "editor::GoToLine"),
    // Rust default-windows.json: session-only buffer font zoom.
    defaultBinding("ctrl-=", "autocode::IncreaseBufferFontSize"),
    defaultBinding("ctrl-shift-=", "autocode::IncreaseBufferFontSize"),
    defaultBinding("ctrl--", "autocode::DecreaseBufferFontSize"),
    defaultBinding("ctrl-0", "autocode::ResetBufferFontSize"),
};

fn defaultBinding(keys: []const u8, action: []const u8) Binding {
    return .{
        .context = "",
        .keystrokes = keys,
        .action = .{ .name = action },
        .use_key_equivalents = false,
    };
}

/// User terminal preferences. Strings and lists borrow the owning config snapshot.
pub const Terminal = struct {
    pub const Program = struct {
        program: []const u8,
        args: []const []const u8 = &.{},
    };
    pub const Shell = union(enum) { system, program: Program };
    pub const Directory = union(enum) {
        current_file_directory,
        current_project_directory,
        first_project_directory,
        always_home,
        always: []const u8,
    };
    pub const Variable = struct { name: []const u8, value: []const u8 };
    pub const CursorShape = enum { block, underline, bar, hollow };
    pub const Blink = enum { terminal_controlled, off, on };
    pub const Switch = enum { on, off };
    pub const Bell = enum { off, system };
    pub const Dock = enum { bottom, left, right };
    pub const Scrollbar = enum { auto, system, always, never };
    pub const venv_directories: []const []const u8 = &.{ ".env", "env", ".venv", "venv" };

    pub const Change = union(enum) {
        shell: Shell,
        working_directory: Directory,
        font_size: ?f32,
        font_family: ?[]const u8,
        font_weight: u16,
        cursor_shape: CursorShape,
        blinking: Blink,
        alternate_scroll: Switch,
        option_as_meta: bool,
        copy_on_select: bool,
        keep_selection_on_copy: bool,
        open_links_in_mouse_mode: bool,
        bell: Bell,
        dock: Dock,
        default_width: f32,
        default_height: f32,
        max_scroll_history_lines: u32,
        scroll_multiplier: f32,
        minimum_contrast: f32,
        breadcrumbs: bool,
        scrollbar: Scrollbar,
    };

    pub const min_font_size = 6;
    pub const max_font_size = 96;
    pub const max_history = 100_000;
    pub const min_dock_extent = 112;
    pub const max_dock_extent = 4096;
    pub const max_scroll_multiplier = 20;
    pub const default_font_features: []const ui.text_system.Feature = &.{.{ .tag = "calt".*, .value = 0 }};

    shell: Shell = .system,
    working_directory: Directory = .current_project_directory,
    env: []const Variable = &.{},
    font_size: ?f32 = null,
    font_family: ?[]const u8 = null,
    font_fallbacks: ?[]const []const u8 = null,
    font_weight: u16 = 400,
    font_features: []const ui.text_system.Feature = default_font_features,
    line_height: f32 = 1.3,
    cursor_shape: CursorShape = .block,
    blinking: Blink = .terminal_controlled,
    alternate_scroll: Switch = .on,
    option_as_meta: bool = false,
    copy_on_select: bool = false,
    keep_selection_on_copy: bool = true,
    open_links_in_mouse_mode: bool = true,
    bell: Bell = .off,
    dock: Dock = .bottom,
    default_width: f32 = 640,
    default_height: f32 = 320,
    /// Opt in before adding workspace executables to a new shell's PATH.
    detect_venv: ?[]const []const u8 = null,
    max_scroll_history_lines: u32 = 10_000,
    scroll_multiplier: f32 = 1,
    minimum_contrast: f32 = 45,
    breadcrumbs: bool = false,
    scrollbar: Scrollbar = .auto,
};

/// Borrowed immutable color layers in descending precedence, plus a built-in palette.
pub const SyntaxPalette = struct {
    pub const Colors = std.StringHashMapUnmanaged(Color);

    layers: [3]Colors = @splat(.empty),
    dark: bool = false,

    /// Searches named scopes before parents, then uses the built-in appearance palette.
    pub fn color(self: *const SyntaxPalette, scope: []const u8) ?Color {
        var name = scope;
        while (true) {
            for (&self.layers) |*layer| if (layer.get(name)) |ink| return ink;
            name = parent(name) orelse break;
        }
        name = scope;
        while (true) {
            if (defaults.get(name)) |ink| return .hex(if (self.dark) ink[0] else ink[1]);
            name = parent(name) orelse return null;
        }
    }

    /// Compares palette values, not the backing allocations (e.g. after reloading settings).
    pub fn eql(self: SyntaxPalette, other: SyntaxPalette) bool {
        if (self.dark != other.dark) return false;
        for (&self.layers, &other.layers) |*left, *right| {
            if (left.count() != right.count()) return false;
            var it = left.iterator();
            while (it.next()) |entry| {
                const ink = right.get(entry.key_ptr.*) orelse return false;
                if (!std.meta.eql(entry.value_ptr.*, ink)) return false;
            }
        }
        return true;
    }
};

fn parent(scope: []const u8) ?[]const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, scope, '.') orelse return null;
    return scope[0..dot];
}

// Dark/Light pairs from Rust Autocode's theme family for the Zig preview captures.
// Plain variables use editor text.
const defaults = std.StaticStringMap([2]u24).initComptime(.{
    .{ "attribute", .{ 0xf472b6, 0xbe185d } },
    .{ "boolean", .{ 0xfacc15, 0xa16207 } },
    .{ "comment", .{ 0x92929a, 0x6b7280 } },
    .{ "constant", .{ 0xfacc15, 0xa16207 } },
    .{ "function", .{ 0x60a5fa, 0x2563eb } },
    .{ "keyword", .{ 0x8b7cf6, 0x5b43e8 } },
    .{ "label", .{ 0x60a5fa, 0x2563eb } },
    .{ "number", .{ 0xfacc15, 0xa16207 } },
    .{ "operator", .{ 0xa1a1aa, 0x52525b } },
    .{ "property", .{ 0xf472b6, 0xbe185d } },
    .{ "punctuation", .{ 0xa1a1aa, 0x52525b } },
    .{ "string", .{ 0x34d399, 0x15803d } },
    .{ "string.escape", .{ 0x22d3ee, 0x0e7490 } },
    .{ "tag", .{ 0x60a5fa, 0x2563eb } },
    .{ "tag.component", .{ 0xc084fc, 0x7e22ce } },
    .{ "tag.delimiter", .{ 0xa1a1aa, 0x52525b } },
    .{ "tag.punctuation", .{ 0xa1a1aa, 0x52525b } },
    .{ "type", .{ 0xc084fc, 0x7e22ce } },
});
