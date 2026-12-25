//! Opt-in appearance for editable multiline text fields.
pub const Appearance = struct {
    pub const MultiCursor = enum { alt, ctrl_or_cmd };
    pub const CursorShape = enum { bar, block, underline, hollow };
    pub const HideMouse = enum { never, on_typing, on_typing_and_action };
    pub const LineHighlight = enum { none, gutter, line, all };

    /// Null preserves ordinary single-caret pointer behavior.
    multi_cursor_modifier: ?MultiCursor = null,
    cursor_blink: bool = false,
    cursor_animation: bool = false,
    cursor_shape: CursorShape = .bar,
    hide_mouse: HideMouse = .never,
    reduce_motion: bool = false,
    current_line_highlight: LineHighlight = .none,
    selection_highlight: bool = false,
    rounded_selection: bool = false,
    /// Minimum perceptual lightness contrast for text over highlights (0–106).
    minimum_contrast_for_highlights: f32 = 0,
    show_wrap_guides: bool = false,
    /// One-based em columns measured using the editor's space advance.
    wrap_guides: []const u16 = &.{},
};
