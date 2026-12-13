//! Native, inert document previews. The existing code toolbar owns the unmodified source.
const std = @import("std");
const ui = @import("zigui_ui");
const math = @import("markdown_math.zig");
const mermaid = @import("markdown_mermaid.zig");
const flow = @import("markdown_flow.zig");

/// Return false without drawing if the body should remain ordinary copyable code.
pub fn fence(c: *ui.Context, language: []const u8, text: []const u8, size: f32) bool {
    if (std.ascii.eqlIgnoreCase(language, "mermaid")) {
        const graph = mermaid.parse(c.alloc(), text) orelse return false;
        flow.draw(c, graph, text, size);
        return true;
    }
    if (std.ascii.eqlIgnoreCase(language, "math") or
        std.ascii.eqlIgnoreCase(language, "latex") or std.ascii.eqlIgnoreCase(language, "tex"))
    {
        const body = std.mem.trim(u8, text, " \t\r\n");
        for ([_][2][]const u8{ .{ "$$", "$$" }, .{ "\\[", "\\]" }, .{ "$", "$" } }) |pair| {
            const rest = std.mem.cutPrefix(u8, body, pair[0]) orelse continue;
            const inner = std.mem.cutSuffix(u8, rest, pair[1]) orelse return false;
            return formula(c, inner, size);
        }
        return formula(c, body, size);
    }
    return false;
}

/// Center short expressions. Keep oversized expressions scrollable from their left edge.
pub fn formula(c: *ui.Context, tex: []const u8, size: f32) bool {
    const style = c.theme.textStyle(.{ .size = size * 1.16 });
    const box = math.layout(c, tex, style, true) orelse return false;
    const index: u32 = @intCast(c.nodes.items.len);
    const canvas = ui.canvas(c, .{
        .width = .fill,
        .min_width = box.width + 8,
        .height = .{ .px = box.height + 8 },
    });
    const node = c.node(index);
    node.built_width = canvas.size.w;
    node.name = tex;
    node.semantic = .text;
    box.paint(canvas, @max(4, (canvas.size.w - box.width) / 2), 4, c.theme.text);
    return true;
}
