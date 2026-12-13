//! Frame-local Markdown actions. Only the desktop host can access files or open a browser.
const std = @import("std");
const ui = @import("zigui_ui");
const md = @import("zigui_markdown");
const footnotes = @import("markdown_notes.zig");

/// Host hooks are borrowed during drawing. Neither callback may retain frame bytes.
/// A null base denotes a chat message relative to the trusted workspace root.
pub const Resources = struct {
    context: *anyopaque,
    image: *const fn (*anyopaque, ?[]const u8, []const u8) ?ui.Image,
    open: *const fn (*anyopaque, ?[]const u8, []const u8) void,
};

/// Anchor requests survive one layout pass, never borrowing source or frame text.
pub const Jump = struct {
    target: ?u64 = null,
};

/// One preview or one transcript entry. Local fragments cannot cross message boundaries.
pub const Actions = struct {
    resources: ?Resources = null,
    base: ?[]const u8 = null,
    viewport: ui.Id = 0,
    jump: ?*Jump = null,
    notes: ?*footnotes.Notes = null,

    pub fn follow(self: Actions, c: *ui.Context, dest: []const u8) void {
        if (dest.len == 0) return;
        if (dest[0] == '#' and self.base != null and dest.len >= 3 and dest[1] == 'L' and
            std.ascii.isDigit(dest[2]) and self.resources != null)
        {
            const host = self.resources.?;
            host.open(host.context, self.base, dest);
        } else if (dest[0] == '#') {
            const jump = self.jump orelse return;
            jump.target = anchor(dest[1..]) orelse return;
            c.changed = true;
        } else if (self.resources) |host| host.open(host.context, self.base, dest);
    }

    pub fn lookup(self: Actions, dest: []const u8) ?ui.Image {
        const host = self.resources orelse return null;
        return host.image(host.context, self.base, dest);
    }
};

/// Decode a fragment once. Only its normalized heading identity is retained.
pub fn anchor(fragment: []const u8) ?u64 {
    var buf: [4096]u8 = undefined;
    if (fragment.len > buf.len) return null;
    var n: usize = 0;
    var i: usize = 0;
    while (i < fragment.len) : (i += 1) {
        if (fragment[i] == '%') {
            if (i + 3 > fragment.len) return null;
            buf[n] = std.fmt.parseInt(u8, fragment[i + 1 .. i + 3], 16) catch return null;
            i += 2;
        } else buf[n] = fragment[i];
        n += 1;
    }
    if (!std.unicode.utf8ValidateSlice(buf[0..n])) return null;
    return slug(buf[0..n], 0);
}

fn slug(label: []const u8, suffix: usize) u64 {
    var hash = std.hash.Wyhash.init(0);
    for (std.mem.trim(u8, label, " \t\r\n")) |ch| {
        if (std.ascii.isWhitespace(ch)) {
            hash.update("-");
        } else if (ch >= 128 or std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_') {
            hash.update(&.{std.ascii.toLower(ch)});
        }
    }
    if (suffix > 0) {
        var digits: [32]u8 = undefined;
        hash.update(std.fmt.bufPrint(&digits, "-{d}", .{suffix}) catch unreachable);
    }
    return hash.final();
}

/// Resolve only on demand. Repeated headings use the usual -1, -2 suffixes.
pub fn reveal(c: *ui.Context, doc: *const md.Document, first: u32, actions: Actions) void {
    const jump = actions.jump orelse return;
    const target = jump.target orelse return;
    if (actions.viewport == 0) return;
    var counts: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    var child = first;
    for (doc.blocks()) |block| {
        if (block.kind == .footnote) continue;
        const node = c.node(child);
        child = node.next;
        if (node.id != c.node(first).id or target != slug("", 0)) {
            if (block.kind != .heading) continue;
            const heading = if (block.quote_depth > 0) c.node(node.last_child) else node;
            const label = heading.name orelse c.node(heading.first_child).name orelse
                block.text.slice(doc.source());
            const key = slug(label, 0);
            const seen = counts.getOrPut(c.alloc(), key) catch return;
            if (!seen.found_existing) seen.value_ptr.* = 0;
            const suffix = seen.value_ptr.*;
            seen.value_ptr.* += 1;
            if (slug(label, suffix) != target) continue;
        }
        if (c.revealScrollChild(actions.viewport, node.id)) {
            jump.target = null;
            // The click may have moved its own link off screen. Don't leave a floating
            // destination tooltip over the heading or keep Enter bound to a hidden link.
            c.setFocus(0);
        } else c.changed = true;
        return;
    }
    jump.target = null;
}

/// One hit rectangle per wrapped piece. Keyboard activation uses the first piece only.
pub fn linkBox(
    c: *ui.Context,
    actions: Actions,
    dest: []const u8,
    label: []const u8,
    rect: ui.Rect,
    first: bool,
    piece: usize,
    ref: ?*footnotes.Reference,
) void {
    if (ref == null and (dest.len == 0 or (actions.resources == null and dest[0] != '#'))) return;
    // A streaming edit must not redirect an in-flight pointer press to a replaced target.
    c.keyInt(std.hash.Wyhash.hash(piece, dest));
    const area = ui.div(c).absolute(rect.x, rect.y).size(rect.w, rect.h);
    defer area.end();
    const hit = area.interact(.{ .name = if (first) label else null, .focusable = first });
    if (first) c.node(area.index).semantic = .{ .button = .{} };
    if (hit.focused) _ = area.border(c.theme.focus, c.theme.controls.focus_width);
    if (hit.hovered or hit.focused) {
        _ = area.bg(c.theme.accent.withAlpha(0.12));
        ui.tooltip(c, hit.id, if (ref != null) label else dest);
    }
    if (ref) |citation| {
        if (first) citation.origin = area.id();
        if (hit.clicked) actions.notes.?.clicked = citation;
    } else if (hit.clicked) actions.follow(c, dest);
}
