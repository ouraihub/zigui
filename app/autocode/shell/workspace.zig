//! Workspace presentation. The host owns every snapshot and preview supplied here.
const std = @import("std");
const ui = @import("zigui_ui");
const project = @import("autocode_project");
const Locale = @import("autocode_i18n").Locale;
const markdown = @import("zigui_markdown");
const document_view = @import("markdown_view.zig");
const Span = @import("autocode_settings").HighlightSpan;
const highlights = @import("highlight_preview.zig");
pub const language_service = @import("language_service.zig");
pub const FileIcons = @import("file_icons.zig").Icons;
pub const FileIconsProvider = @import("file_icons.zig").Provider;

pub const Workspace = struct {
    pub const Snapshot = struct {
        revision: usize,
        path: usize,
        rows: usize,
        count: usize,
    };
    const Target = struct {
        snapshot: Snapshot,
        line: usize,
        start: usize,
        end: usize,
        reveal: bool = true,
    };
    pub const LanguageService = language_service.View;

    status: enum { absent, loading, ready, failed } = .absent,
    entries: []const project.Entry = &.{},
    selection: ?[]const u8 = null,
    open_request: ?[]const u8 = null,
    watch_failed: bool = false,
    preview: union(enum) {
        none,
        loading,
        lines: []const []const u8,
        invalid,
        oversized,
        failed,
    } = .none,
    markdown_doc: ?*const markdown.Document = null,
    /// Borrowed from the current host-owned preview and configuration snapshots.
    language_name: ?[]const u8 = null,
    source: []const u8 = "",
    source_spans: []const Span = &.{},
    lsp: LanguageService = .{},
    show_source: bool = false,
    navigation_revision: usize = 0,
    navigation: ?Target = null,
    font_size: f32 = 15,
    /// Borrows the active theme's immutable syntax colors from the host.
    syntax: @import("autocode_settings").SyntaxPalette = .{},
    /// Host-supplied icon theme; built-in glyphs when unset.
    icons: FileIcons = .{},
    // Owns only IDs of collapsed folders. Snapshots can be replaced independently.
    collapsed: std.StringHashMapUnmanaged(void) = .empty,
    visible: std.ArrayList(usize) = .empty,
    // Index into entries, remapped on snapshot replacement while the selection survives.
    tree_reveal: ?struct { index: usize, selection_address: usize } = null,
    dirty: bool = true,

    pub fn deinit(self: *Workspace, allocator: std.mem.Allocator) void {
        var keys = self.collapsed.keyIterator();
        while (keys.next()) |key| allocator.free(key.*);
        self.collapsed.deinit(allocator);
        self.visible.deinit(allocator);
        self.* = undefined;
    }

    /// Releases project-specific state while retaining display settings and icon provider.
    pub fn clearProject(self: *Workspace, allocator: std.mem.Allocator) void {
        const font_size = self.font_size;
        const icons = self.icons;
        const syntax = self.syntax;
        const navigation_revision = self.navigation_revision +% 1;
        self.deinit(allocator);
        self.* = .{ .font_size = font_size, .icons = icons, .syntax = syntax, .navigation_revision = navigation_revision };
    }

    pub fn setEntries(self: *Workspace, entries: []const project.Entry) void {
        self.entries = entries;
        self.dirty = true;
        if (self.tree_reveal != null) {
            if (self.revealPath()) |path| {
                if (self.fileIndex(path)) |index| {
                    self.tree_reveal.?.index = index;
                    return;
                }
            }
            self.tree_reveal = null;
        }
    }

    fn fileIndex(self: *const Workspace, path: []const u8) ?usize {
        for (self.entries, 0..) |entry, index| {
            if (entry.kind == .file and entry.depth != 0 and std.mem.eql(u8, entry.id, path)) return index;
        }
        return null;
    }

    fn selectedFileIndex(self: *const Workspace) ?usize {
        if (self.status != .ready) return null;
        return self.fileIndex(self.selection orelse return null);
    }

    fn revealPath(self: *const Workspace) ?[]const u8 {
        const pending = self.tree_reveal orelse return null;
        const path = self.selection orelse return null;
        return if (@intFromPtr(path.ptr) == pending.selection_address) path else null;
    }

    pub fn canRevealSelection(self: *const Workspace) bool {
        return self.selectedFileIndex() != null;
    }

    pub fn revealSelection(self: *Workspace, gpa: std.mem.Allocator) bool {
        const index = self.selectedFileIndex() orelse return false;
        var parent = self.entries[index].parent;
        while (parent) |p| {
            const dir = self.entries[p];
            if (self.collapsed.fetchRemove(dir.id)) |old| {
                gpa.free(old.key);
                self.dirty = true;
            }
            parent = dir.parent;
        }
        self.tree_reveal = .{ .index = index, .selection_address = @intFromPtr(self.selection.?.ptr) };
        return true;
    }

    fn buildVisible(self: *Workspace, allocator: std.mem.Allocator) void {
        if (!self.dirty) return;
        self.visible.clearRetainingCapacity();
        self.visible.ensureTotalCapacity(allocator, self.entries.len) catch
            @panic("workspace tree: out of memory");
        var hidden_below: ?u16 = null;
        for (self.entries, 0..) |entry, index| {
            if (entry.depth == 0) continue;
            if (hidden_below) |depth| {
                if (entry.depth > depth) continue;
                hidden_below = null;
            }
            self.visible.appendAssumeCapacity(index);
            if (self.collapsed.contains(entry.id)) hidden_below = entry.depth;
        }
        self.dirty = false;
    }

    pub fn tree(self: *Workspace, c: *ui.Context, lang: Locale, height: f32) void {
        const opts: ui.TextOptions = .{ .color = c.theme.muted, .wrap = true };
        switch (self.status) {
            .absent => return ui.text(c, lang.text(.no_project), opts),
            .loading => return ui.text(c, lang.text(.loading), opts),
            .failed => return ui.text(c, lang.text(.scan_failed), opts),
            .ready => {},
        }
        if (self.tree_reveal) |pending| {
            const path = self.revealPath();
            if (path == null or !std.mem.eql(u8, path.?, self.entries[pending.index].id)) self.tree_reveal = null;
        }
        self.buildVisible(c.gpa);
        if (self.visible.items.len == 0) return ui.text(c, lang.text(.empty_tree), opts);
        const m = c.theme.controls;
        const row_h = @max(1.4 * c.theme.font_size, m.icon_size + 2 * m.inset);
        const reveal = if (self.tree_reveal) |pending| std.mem.indexOfScalar(usize, self.visible.items, pending.index) else null;
        const list = ui.virtualListReveal(c, "workspace-tree", self.visible.items.len, row_h, height, reveal);
        defer list.end();
        for (self.visible.items[list.first..list.stop], list.first..) |index, visible_index| {
            const entry = self.entries[index];
            const folder = entry.kind == .directory;
            const closed = folder and self.collapsed.contains(entry.id);
            const selected = if (self.selection) |path| std.mem.eql(u8, path, entry.id) else false;
            c.key(entry.id);
            const row = ui.div(c).row().wFull().h(row_h).shrink(0)
                .px(m.inset).gap(m.inset).itemsCenter().clip();
            defer row.end();
            const it = row.interact(.{ .name = entry.id, .cursor = .hand });
            if (reveal == visible_index) {
                c.setFocus(it.id);
                self.tree_reveal = null;
            }
            c.node(row.index).semantic = .{ .button = .{ .selected = if (folder) null else selected } };
            if (it.pressed or selected) {
                _ = row.bg(c.theme.tab_selected_background orelse c.theme.surface_pressed);
            } else if (it.hovered) _ = row.bg(c.theme.surface_hover);
            if (c.focus == it.id) _ = row.border(c.theme.focus, m.stroke);
            const indent = @as(f32, @floatFromInt(@min(entry.depth - 1, 8))) * m.gap;
            if (indent > 0) ui.div(c).w(indent).shrink(0).end();
            if (folder) {
                self.icons.chevron(c, !closed);
            } else ui.div(c).w(m.icon_size).shrink(0).end();
            if (folder) self.icons.folder(c, entry.name, !closed) else self.icons.file(c, entry.name);
            ui.text(c, entry.name, .{ .truncate = true });
            if (!it.clicked) continue;
            if (folder) {
                if (self.collapsed.fetchRemove(entry.id)) |old| {
                    c.gpa.free(old.key);
                } else {
                    const key = c.gpa.dupe(u8, entry.id) catch @panic("workspace tree: out of memory");
                    self.collapsed.put(c.gpa, key, {}) catch @panic("workspace tree: out of memory");
                }
                self.dirty = true;
            } else {
                self.open_request = entry.id;
            }
        }
    }

    /// Every searchable preview supplies logical lines, even without syntax highlighting.
    pub fn documentLines(self: *const Workspace) ?[]const []const u8 {
        if (self.selection == null or self.preview != .lines or self.preview.lines.len == 0) return null;
        return self.preview.lines;
    }

    pub fn documentSnapshot(self: *const Workspace) ?Snapshot {
        const lines = self.documentLines() orelse return null;
        return .{
            .revision = self.navigation_revision,
            .path = @intFromPtr(self.selection.?.ptr),
            .rows = @intFromPtr(lines.ptr),
            .count = lines.len,
        };
    }

    /// Invalidate before the host releases or replaces the borrowed preview.
    pub fn clearNavigation(self: *Workspace) void {
        self.navigation_revision +%= 1;
        self.navigation = null;
    }

    /// Reveal a zero-based line / UTF-8 scalar column, clamped to the document.
    pub fn jumpTo(self: *Workspace, line: usize, column: usize) void {
        const lines = self.documentLines() orelse return;
        const index = @min(line, lines.len - 1);
        const bytes = lines[index];
        var start: usize = 0;
        var remaining = column;
        while (remaining != 0 and start < bytes.len) : (remaining -= 1) {
            start += std.unicode.utf8ByteSequenceLength(bytes[start]) catch 1;
        }
        self.markSource(index, @min(start, bytes.len), @min(start, bytes.len));
    }

    /// Mark byte boundaries in a logical source row, independently of LSP state.
    pub fn markSource(self: *Workspace, line: usize, start: usize, end: usize) void {
        const lines = self.documentLines() orelse return;
        if (line >= lines.len or start > end or end > lines[line].len) return;
        self.navigation = .{ .snapshot = self.documentSnapshot().?, .line = line, .start = start, .end = end };
        self.show_source = true;
    }

    pub fn document(self: *Workspace, c: *ui.Context, lang: Locale, height: f32) void {
        if (self.navigation) |target| {
            if (!std.meta.eql(@as(?Snapshot, target.snapshot), self.documentSnapshot())) self.navigation = null;
        }
        const opts: ui.TextOptions = .{ .color = c.theme.muted, .wrap = true };
        if (self.status == .absent) return ui.text(c, lang.text(.no_project), opts);
        const selection = self.selection orelse return ui.text(c, lang.text(.select_file), opts);
        if (self.language_name) |name| {
            ui.textf(c, .{ .truncate = true, .weight = .semibold }, "{s}  ·  {s}", .{
                selection, name,
            });
        } else ui.textf(c, .{ .truncate = true, .weight = .semibold }, "{s}", .{selection});
        switch (self.preview) {
            .none, .loading => ui.text(c, lang.text(.reading), opts),
            .invalid => ui.text(c, lang.text(.invalid_text), opts),
            .oversized => ui.text(c, lang.text(.too_large), opts),
            .failed => ui.text(c, lang.text(.read_failed), opts),
            .lines => |lines| {
                if (lines.len == 0) {
                    _ = self.lsp.draw(c, lang);
                    return ui.text(c, lang.text(.empty_file), opts);
                }
                var viewport = @max(0, height - self.lsp.draw(c, lang));
                if (self.markdown_doc) |doc| {
                    const toolbar = ui.div(c).row().wFull().gap(c.theme.controls.inset);
                    const prefix = c.theme.font_size * 1.5 + 2 * c.theme.controls.button_pad_y;
                    _ = toolbar.h(prefix).itemsCenter();
                    if (ui.tabButton(c, "formatted", lang.text(.markdown_preview), !self.show_source).clicked) self.show_source = false;
                    if (ui.tabButton(c, "source", lang.text(.markdown_source), self.show_source).clicked) self.show_source = true;
                    toolbar.end();
                    viewport = @max(0, viewport - prefix - c.theme.controls.gap);
                    if (!self.show_source) {
                        document_view.render(c, selection, doc, viewport);
                        return;
                    }
                }
                c.key(selection);
                const slot = ui.div(c).wFull();
                defer slot.end();
                const row_h = self.font_size * 1.5;
                const nav_reveal = if (self.navigation) |target| if (target.reveal) target.line else null else null;
                const list = ui.virtualListReveal(c, "workspace-preview", lines.len, row_h, viewport, self.lsp.reveal orelse nav_reveal);
                if (list.stop != 0) {
                    if (self.lsp.reveal == null) {
                        if (self.navigation) |*target| target.reveal = false;
                    } else {
                        self.lsp.reveal = null;
                        if (nav_reveal != null) c.changed = true;
                    }
                }
                defer list.end();
                for (list.first..list.stop) |index| {
                    c.keyInt(index);
                    const row = ui.div(c).wFull().h(row_h).shrink(0).clip();
                    defer row.end();
                    const line = lines[index];
                    self.lsp.sourceRow(c, row, line, index, self.font_size);
                    const colored = self.source_spans.len != 0 and self.source.len != 0 and
                        highlights.draw(
                            c,
                            &self.syntax,
                            line,
                            @intFromPtr(line.ptr) - @intFromPtr(self.source.ptr),
                            self.source_spans,
                            self.font_size,
                            row_h,
                        );
                    if (colored) {
                        c.node(row.index).name = line;
                        c.node(row.index).semantic = .text;
                    } else ui.text(c, line, .{ .mono = true, .size = self.font_size, .truncate = true });
                    if (self.navigation) |target| if (target.line == index) {
                        _ = row.bg(c.theme.tab_selected_background orelse c.theme.surface_pressed);
                        const style: ui.text_system.TextStyle = .{ .mono = true, .size = self.font_size };
                        const x = c.text.width(line[0..target.start], style);
                        const width = @max(2, c.text.width(line[target.start..target.end], style));
                        ui.div(c).absolute(x, row_h - 2).size(width, 2).bg(c.theme.focus).end();
                    };
                }
            },
        }
    }
};

test "Zig preview renders built-in and imported syntax colors without reparsing" {
    const t = std.testing;
    const Config = @import("autocode_settings").Config;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var zig = try Config.changeExtensions(t.allocator, t.io, tmp.dir, .{
        .install = .{ .path = "examples/extensions/zig" },
    });
    defer zig.deinit();
    var config = try Config.changeExtensions(t.allocator, t.io, tmp.dir, .{
        .install = .{ .path = "examples/extensions/catppuccin" },
    });
    defer config.deinit();
    const line = "const url = \"https://example.test\"; // note";
    var workspace: Workspace = .{ .status = .ready, .preview = .{ .lines = &.{line} } };
    defer workspace.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 600, .h = 320 } });
    defer tester.deinit();
    const view = ui.View.init(&workspace, struct {
        fn draw(model: *Workspace, c: *ui.Context) void {
            model.document(c, .en, 200);
        }
    }.draw);
    for ([_][]const u8{ "src/main.zig", "build.zon" }) |path| {
        workspace.selection = path;
        workspace.source = line;
        workspace.language_name = "Zig";
        const language = config.languages.match(path) orelse return error.MissingLanguage;
        const query = language.query orelse return error.MissingQuery;
        const spans = try query.highlight(t.allocator, t.io, line);
        defer t.allocator.free(spans);
        workspace.source_spans = spans;
        for ([_]struct { theme: []const u8, keyword: u24, string: u24, comment: u24 }{
            .{ .theme = "autocode Light", .keyword = 0x5b43e8, .string = 0x15803d, .comment = 0x6b7280 },
            .{ .theme = "autocode Dark", .keyword = 0x8b7cf6, .string = 0x34d399, .comment = 0x92929a },
            .{ .theme = "Catppuccin Mocha", .keyword = 0xcba6f7, .string = 0xa6e3a1, .comment = 0x9399b2 },
        }) |case| {
            const prefs = config.projectNamedTheme(case.theme) orelse return error.MissingTheme;
            tester.ctx.theme = prefs.theme;
            workspace.syntax = prefs.syntax;
            tester.frame(view);
            var keyword = false;
            var string = false;
            var comment = false;
            for (tester.ctx.nodes.items) |node| if (node.content == .canvas) {
                for (node.content.canvas.shapes.items) |shape| if (shape == .text) {
                    const run = shape.text;
                    const eql = std.mem.eql;
                    if (eql(u8, run.str, "const")) keyword =
                        std.meta.eql(run.color, ui.Color.hex(case.keyword));
                    if (eql(u8, run.str, "\"https://example.test\"")) string =
                        std.meta.eql(run.color, ui.Color.hex(case.string));
                    if (eql(u8, run.str, "// note")) comment =
                        std.meta.eql(run.color, ui.Color.hex(case.comment));
                };
            };
            try t.expect(keyword and string and comment);
        }
        workspace.language_name = null;
        workspace.source_spans = &.{};
        tester.frame(view);
        try t.expect((try tester.node(line)).content == .text);
    }
}

test "source navigation clamps scalar positions and invalidates on replacement" {
    var space: Workspace = .{ .selection = "notes.md", .preview = .{ .lines = &.{ "a😀é", "尾" } } };
    space.jumpTo(0, 2);
    try std.testing.expect(space.show_source);
    try std.testing.expectEqual(@as(usize, 5), space.navigation.?.start);
    space.jumpTo(99, 99);
    try std.testing.expectEqual(@as(usize, 1), space.navigation.?.line);
    try std.testing.expectEqual(@as(usize, 3), space.navigation.?.start);
    const snapshot = space.documentSnapshot();
    space.clearNavigation();
    try std.testing.expect(space.navigation == null);
    try std.testing.expect(!std.meta.eql(snapshot, space.documentSnapshot()));
}

test "source navigation reveals a row outside the initial viewport" {
    const t = std.testing;
    var lines: [100][]const u8 = @splat("ordinary row");
    lines[99] = "distant target";
    var space: Workspace = .{
        .status = .ready,
        .selection = "notes.txt",
        .preview = .{ .lines = &lines },
    };
    defer space.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 600, .h = 320 } });
    defer tester.deinit();
    const view = ui.View.init(&space, struct {
        fn draw(model: *Workspace, c: *ui.Context) void {
            model.document(c, .en, 200);
        }
    }.draw);
    tester.frame(view);
    try t.expect(!tester.has("distant target"));
    space.jumpTo(99, 4);
    tester.frame(view);
    try tester.expectText("distant target");
    try t.expect(!space.navigation.?.reveal);
}
