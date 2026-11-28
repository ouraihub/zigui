//! File and folder icons supplied by the host's active icon theme. The shell knows only SVG
//! bytes; theme parsing and package lookup stay with the host.
const ui = @import("zigui_ui");

/// Returns SVG candidates that outlive the frame, ordered before the generic glyph.
pub const Provider = struct {
    pub const Sources = struct { primary: ?[]const u8 = null, backup: ?[]const u8 = null };

    ptr: *anyopaque,
    file: *const fn (ptr: *anyopaque, name: []const u8) Sources,
    folder: *const fn (ptr: *anyopaque, name: []const u8, expanded: bool) Sources,
    chevron: *const fn (ptr: *anyopaque, expanded: bool) Sources,
};

/// The provider and the cache that owns rasterized pixels. Both are owned by the host.
pub const Icons = struct {
    provider: ?Provider = null,
    cache: ?*ui.SvgCache = null,
    /// Mono themes follow the text color; colored themes keep their own palette.
    tint: bool = false,

    pub fn file(self: Icons, c: *ui.Context, name: []const u8) void {
        const p = self.provider orelse return ui.icon(c, .file, null);
        draw(c, self, p.file(p.ptr, name), .file);
    }

    pub fn folder(self: Icons, c: *ui.Context, name: []const u8, expanded: bool) void {
        const p = self.provider orelse return ui.icon(c, .folder, null);
        draw(c, self, p.folder(p.ptr, name, expanded), .folder);
    }

    pub fn chevron(self: Icons, c: *ui.Context, expanded: bool) void {
        const glyph: ui.Icon = if (expanded) .chevron_down else .chevron_right;
        const p = self.provider orelse return ui.icon(c, glyph, null);
        draw(c, self, p.chevron(p.ptr, expanded), glyph);
    }
};

fn draw(c: *ui.Context, icons: Icons, source: Provider.Sources, fallback: ui.Icon) void {
    const bytes = source.primary orelse source.backup orelse return ui.icon(c, fallback, null);
    const cache = icons.cache orelse return ui.icon(c, fallback, null);
    ui.svgIcon(c, cache, bytes, fallback, .{
        .tint = if (icons.tint) c.theme.text else null,
        .fallback_svg = if (source.primary != null) source.backup else null,
    });
}
