//! Semantic colors and sizes. Widgets read these, never literal colors, so an app restyles
//! itself by swapping one value.
const Color = @import("types.zig").Color;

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
    controls: ControlMetrics = .{},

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
