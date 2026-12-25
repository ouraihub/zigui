//! Semantic colors and sizes. Widgets read these, never literal colors, so an app restyles
//! itself by swapping one value.
const Color = @import("types.zig").Color;
const text_mod = @import("../text/system.zig");

/// Logical sizing tokens for value controls and separators.
pub const ControlMetrics = struct {
    gap: f32 = 8,
    inset: f32 = 3,
    stroke: f32 = 1,
    focus_width: f32 = 2,
    toggle_height: f32 = 20,
    track_width: f32 = 160,
    track_height: f32 = 6,
    icon_size: f32 = 16,
    button_pad_x: f32 = 12,
    button_pad_y: f32 = 6,
    checkbox_radius: f32 = 4,
    check_stroke: f32 = 1.75,
};

pub const Theme = struct {
    background: Color,
    surface: Color,
    surface_hover: Color,
    surface_pressed: Color,
    border: Color,
    text: Color,
    muted: Color,
    accent: Color,
    accent_hover: Color,
    accent_pressed: Color,
    accent_text: Color,
    focus: Color,
    /// Optional region colors; hosts may fall back to `surface` or `background`.
    title_background: ?Color = null,
    panel_background: ?Color = null,
    content_background: ?Color = null,
    tab_selected_background: ?Color = null,
    radius: f32 = 6,
    font_size: f32 = 14,
    /// Borrowed for as long as this theme is used. Applies to proportional text by default.
    font: text_mod.Font = .{},
    font_weight: text_mod.Weight = .regular,
    reduce_motion: bool = false,
    text_rendering: text_mod.RenderingMode = .platform_default,
    controls: ControlMetrics = .{},

    pub const TextStyleOptions = struct {
        size: ?f32 = null,
        weight: ?text_mod.Weight = null,
        mono: bool = false,
        /// A complete replacement: `.{}` selects the native default instead of the theme font.
        font: ?text_mod.Font = null,
    };

    /// Use the same resolved style to measure and paint. Monospace requests bypass the
    /// proportional theme family unless the caller explicitly supplies a font.
    pub fn textStyle(th: Theme, opts: TextStyleOptions) text_mod.TextStyle {
        return .{
            .size = opts.size orelse th.font_size,
            .weight = opts.weight orelse th.font_weight,
            .mono = opts.mono,
            .font = opts.font orelse if (opts.mono) .{} else th.font,
        };
    }

    pub const light: Theme = .{
        .background = .hex(0xffffff),
        .surface = .hex(0xf1f3f5),
        .surface_hover = .hex(0xe6e9ed),
        .surface_pressed = .hex(0xd8dce2),
        .border = .hex(0xd0d5dc),
        .text = .hex(0x1d2129),
        .muted = .hex(0x6b7280),
        .accent = .hex(0x2563eb),
        .accent_hover = .hex(0x1d4fd8),
        .accent_pressed = .hex(0x1a43b8),
        .accent_text = .hex(0xffffff),
        .focus = .hex(0x60a5fa),
    };

    pub const dark: Theme = .{
        .background = .hex(0x1b1d22),
        .surface = .hex(0x262a31),
        .surface_hover = .hex(0x30353d),
        .surface_pressed = .hex(0x3a4049),
        .border = .hex(0x3a4049),
        .text = .hex(0xe6e8eb),
        .muted = .hex(0x9aa1ab),
        .accent = .hex(0x3b82f6),
        .accent_hover = .hex(0x4f8ff7),
        .accent_pressed = .hex(0x2f6fdc),
        .accent_text = .hex(0xffffff),
        .focus = .hex(0x93c5fd),
    };
};
