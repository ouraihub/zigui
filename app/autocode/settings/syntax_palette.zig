//! Editor-only colors. Built-in roles come from Rust Autocode's theme family.
const std = @import("std");
const Color = @import("zigui_ui").Color;

pub const Colors = std.StringHashMapUnmanaged(Color);

/// Borrowed immutable color layers in descending precedence, plus a built-in palette.
pub const Palette = struct {
    layers: [3]Colors = @splat(.empty),
    dark: bool = false,

    /// Searches named scopes before parents, then uses the built-in appearance palette.
    pub fn color(self: *const Palette, scope: []const u8) ?Color {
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
    pub fn eql(self: Palette, other: Palette) bool {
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

// Dark/Light pairs for the captures used by the Zig preview. Plain variables use editor text.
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
