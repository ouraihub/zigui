//! Borrowed workbench settings values. No configuration loading or extension management.
const std = @import("std");
const Color = @import("zigui_ui").Color;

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
};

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
    pub const Change = union(enum) {
        shell: Shell,
        working_directory: Directory,
        font_size: ?f32,
        font_family: ?[]const u8,
    };

    pub const min_font_size = 6;
    pub const max_font_size = 96;

    shell: Shell = .system,
    working_directory: Directory = .current_project_directory,
    env: []const Variable = &.{},
    font_size: ?f32 = null,
    font_family: ?[]const u8 = null,
    font_fallbacks: ?[]const []const u8 = null,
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
    .{ "type", .{ 0xc084fc, 0x7e22ce } },
});
