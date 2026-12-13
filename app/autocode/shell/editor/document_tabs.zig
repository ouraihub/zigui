//! Path tabs for the host's one live document. Dirty buffers remain owned by the editor.
const std = @import("std");
const E = @import("autocode_settings_contract").editor;
const Allocator = std.mem.Allocator;

pub const Source = enum {
    direct,
    project_panel,
    finder,
    excerpt,
    code_navigation,
    tab,

    fn isPreview(self: Source, prefs: *const E.Settings) bool {
        const id: E.Id = switch (self) {
            .direct, .tab => return false,
            .project_panel => .preview_tabs_enable_preview_from_project_panel,
            .finder => .preview_tabs_enable_preview_from_file_finder,
            .excerpt => .preview_tabs_enable_preview_from_multibuffer,
            .code_navigation => .preview_tabs_enable_preview_file_from_code_navigation,
        };
        return prefs.flag(.preview_tabs_enabled, null) and prefs.flag(id, null);
    }
};

pub const ClosePolicy = enum { history, neighbour, left_neighbour };
pub const GitStatus = enum { added, modified, deleted };
pub const Diagnostic = enum { warning, err };

pub const Item = struct {
    path: []const u8,
    used: u64,
    preview: bool,
    pinned: bool = false,
    git: ?GitStatus = null,
    diagnostic: ?Diagnostic = null,
};

pub const Tabs = struct {
    list: std.ArrayList(Item) = .empty,
    pinned: usize = 0,
    serial: u64 = 0,

    pub fn deinit(self: *Tabs, gpa: Allocator) void {
        for (self.list.items) |entry| gpa.free(entry.path);
        self.list.deinit(gpa);
        self.* = .{};
    }

    pub fn find(self: *const Tabs, path: []const u8) ?usize {
        for (self.list.items, 0..) |item, i| if (samePath(item.path, path)) return i;
        return null;
    }

    /// Promote the source tab before navigating away, unless preview retention is enabled.
    pub fn leaveForNavigation(self: *Tabs, prefs: *const E.Settings, path: []const u8) void {
        if (prefs.flag(.preview_tabs_enable_keep_preview_on_code_navigation, null)) return;
        if (self.find(path)) |i| self.list.items[i].preview = false;
    }

    pub fn open(self: *Tabs, gpa: Allocator, prefs: *const E.Settings, path: []const u8, previous: ?[]const u8, source: Source, drafts: []const []const u8) Allocator.Error!void {
        if (!prefs.flag(.preview_tabs_enabled, null)) {
            for (self.list.items) |*item| item.preview = false;
        }
        if (source == .code_navigation) {
            if (previous) |old| if (!samePath(old, path)) self.leaveForNavigation(prefs, old);
        }
        const preview = source.isPreview(prefs) and !isDraft(path, drafts);
        self.serial +%= 1;
        if (self.find(path)) |i| {
            const item = &self.list.items[i];
            if (!preview and source != .tab) item.preview = false;
            item.used = self.serial;
        } else {
            const copy = try gpa.dupe(u8, path);
            errdefer gpa.free(copy);
            const entry: Item = .{ .path = copy, .used = self.serial, .preview = preview };
            if (preview) for (self.list.items, 0..) |*item, i| {
                if (!item.preview) continue;
                if (isDraft(item.path, drafts)) {
                    item.preview = false;
                    continue;
                }
                gpa.free(item.path);
                self.list.items[i] = entry;
                self.trim(gpa, prefs, copy, drafts);
                return;
            };
            try self.list.append(gpa, entry);
        }
        self.trim(gpa, prefs, path, drafts);
    }

    pub fn trim(self: *Tabs, gpa: Allocator, prefs: *const E.Settings, active: ?[]const u8, drafts: []const []const u8) void {
        const limit: usize = @intFromFloat(prefs.number(.max_tabs, null));
        if (limit == 0) return;
        while (self.list.items.len > limit) {
            var oldest: ?usize = null;
            for (self.list.items[self.pinned..], self.pinned..) |item, i| {
                if (active != null and samePath(active.?, item.path)) continue;
                if (isDraft(item.path, drafts)) continue;
                if (oldest == null or item.used < self.list.items[oldest.?].used) oldest = i;
            }
            self.remove(gpa, oldest orelse break);
        }
    }

    pub fn togglePin(self: *Tabs, i: usize) void {
        var entry = self.list.orderedRemove(i);
        if (entry.pinned) self.pinned -= 1;
        entry.pinned = !entry.pinned;
        entry.preview = false;
        self.list.insertAssumeCapacity(self.pinned, entry);
        if (entry.pinned) self.pinned += 1;
    }

    pub fn remove(self: *Tabs, gpa: Allocator, i: usize) void {
        const entry = self.list.orderedRemove(i);
        if (entry.pinned) self.pinned -= 1;
        gpa.free(entry.path);
    }

    pub fn replacement(self: *const Tabs, closing: usize, policy: ClosePolicy) ?[]const u8 {
        const items = self.list.items;
        if (items.len < 2) return null;
        const left = if (closing > 0) closing - 1 else 1;
        const next = switch (policy) {
            .left_neighbour => left,
            .neighbour => if (closing + 1 < items.len) closing + 1 else left,
            .history => blk: {
                var newest = left;
                for (items, 0..) |item, i| {
                    if (i != closing and item.used > items[newest].used) newest = i;
                }
                break :blk newest;
            },
        };
        return items[next].path;
    }
};

pub fn isDraft(path: []const u8, drafts: []const []const u8) bool {
    for (drafts) |draft| if (samePath(path, draft)) return true;
    return false;
}

pub fn samePath(a: []const u8, b: []const u8) bool {
    if (@import("builtin").os.tag == .windows) return std.ascii.eqlIgnoreCase(a, b);
    return std.mem.eql(u8, a, b);
}

test "preview tabs reuse one slot without closing pinned or dirty documents" {
    const t = std.testing;
    var prefs: E.Settings = .{};
    var tabs: Tabs = .{};
    defer tabs.deinit(t.allocator);
    try tabs.open(t.allocator, &prefs, "a.zig", null, .project_panel, &.{});
    try tabs.open(t.allocator, &prefs, "b.zig", "a.zig", .project_panel, &.{});
    try t.expect(tabs.find("a.zig") == null);
    tabs.togglePin(tabs.find("b.zig").?);
    try tabs.open(t.allocator, &prefs, "c.zig", "b.zig", .project_panel, &.{});
    try tabs.open(t.allocator, &prefs, "d.zig", "c.zig", .project_panel, &.{"c.zig"});
    prefs.global[@backingInt(E.Id.max_tabs)] = .{ .number = 1 };
    tabs.trim(t.allocator, &prefs, "d.zig", &.{"c.zig"});
    try t.expectEqual(@as(usize, 3), tabs.list.items.len);
    const closing = tabs.find("c.zig").?;
    try t.expectEqualStrings("b.zig", tabs.replacement(closing, .left_neighbour).?);
    try t.expectEqualStrings("d.zig", tabs.replacement(closing, .neighbour).?);
}
