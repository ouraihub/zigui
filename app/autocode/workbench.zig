//! UI-thread workspace ownership and translation of background results into shell snapshots.
const std = @import("std");
const ui = @import("zigui_ui");
const base = @import("zigui_base");
const project = @import("autocode_project");
const Shell = @import("autocode_shell").Shell;
const settings = @import("autocode_settings");
const appearance = @import("platform/windows/appearance.zig");
const markdown = @import("zigui_markdown");
const Terminal = @import("platform/windows/terminal.zig").Terminal;
const ExtensionHost = @import("extension_host.zig").Host;
const file_icons = @import("icon_provider.zig");
const lsp = @import("lsp/controller.zig");
const locations = @import("workspace_locations.zig");
const search_host = @import("project_search_host.zig");

pub const Workbench = struct {
    allocator: std.mem.Allocator,
    /// Borrowed stable slot; its snapshot is replaced only between frames.
    config: *settings.Config,
    retired_config: ?settings.Config = null,
    window: *ui.platform.Window,
    log: base.Logger,
    io: std.Io,
    workspace_path: ?[]u8 = null,
    applied_theme_name: ?[]const u8 = null,
    terminal: ?*Terminal = null,
    terminal_buffer: [Terminal.snapshot_capacity]u8 = undefined,
    shell: Shell = .{},
    /// Null only in tests that build a workbench without a page host.
    extensions: ?*ExtensionHost = null,
    /// Switches the tree's icon theme; null when the host provides no icon themes.
    icons: ?*file_icons.Provider = null,
    recent: ?struct { history: *@import("recent_projects.zig").History, dir: std.Io.Dir } = null,
    worker: ?*project.Worker = null,
    generation: base.Generation = .{},
    search_generation: base.Generation = .{},
    snapshot: ?project.Snapshot = null,
    selected: ?[]u8 = null,
    bytes: ?[]u8 = null,
    lines: ?[][]const u8 = null,
    markdown_doc: ?markdown.Document = null,
    highlights: ?[]settings.HighlightSpan = null,
    language: lsp.Controller = .{},
    document_generation: base.Generation = .{},
    definition_target: ?lsp.Position = null,
    preview_position: ?@import("autocode_shell").PreviewPosition = null,

    /// Opens the initial project through the same location handler as the File menu.
    pub fn open(self: *Workbench, path: []const u8) void {
        locations.apply(self, .folder, path);
    }

    /// Joins the worker before the window or its wake target can be released.
    pub fn deinit(self: *Workbench) void {
        locations.close(self);
        if (self.terminal) |terminal| terminal.deinit();
        self.shell.deinit(self.allocator);
        if (self.retired_config) |*old| old.deinit();
    }

    pub fn systemAppearance() settings.Appearance {
        return if (appearance.prefersDark()) .dark else .light;
    }

    pub fn settingsChanged(ptr: *anyopaque) void {
        const self: *Workbench = @ptrCast(@alignCast(ptr));
        const system = systemAppearance();
        const picker = &self.shell.theme_picker;
        picker.configured_name = self.config.configuredThemeName(system);
        const name = picker.effectiveName();
        const prefs = self.config.projectNamedTheme(name) orelse self.config.projectUi(system);
        self.applied_theme_name = name;
        var theme = prefs.theme;
        if (self.shell.preferences.density == .compact) {
            theme.controls.gap *= 0.75;
            theme.controls.button_pad_x *= 0.75;
            theme.controls.button_pad_y *= 0.75;
        }
        self.window.ctx.theme = theme;
        self.shell.workspace.font_size = prefs.buffer_font_size;
        self.shell.workspace.syntax = prefs.syntax;
        _ = file_icons.sync(self);
    }

    pub fn beforeFrame(ptr: *anyopaque) void {
        const self: *Workbench = @ptrCast(@alignCast(ptr));
        if (self.terminal) |terminal| {
            const pane = self.shell.terminal.?;
            const state = terminal.snapshot(&self.terminal_buffer);
            // Frame text may borrow this read buffer only until the next frame.
            pane.text = state.text;
            pane.status = if (state.running) .running else .exited;
        }
        const worker = self.worker orelse return;
        defer self.readLanguage();
        var update = worker.take();
        defer update.deinit(self.allocator);
        search_host.receive(self, &update.search, update.search_generation);
        if (update.tree) |tree| {
            if (tree) |snapshot| {
                if (self.snapshot) |*old| old.deinit();
                self.snapshot = snapshot;
                update.tree = null;
                self.shell.workspace.setEntries(self.snapshot.?.items());
                self.shell.workspace.status = .ready;
            } else |err| switch (err) {
                error.Canceled => {}, // Shutdown has no user-visible result.
                else => {
                    self.shell.workspace.status = .failed;
                    self.log.err("app.workspace.scan_failed", .{ .code = base.Code.storage });
                },
            }
        }
        const space = &self.shell.workspace;
        if (update.watch_failed) space.watch_failed = true;
        if (update.preview) |preview| {
            if (!self.generation.isCurrent(update.generation) or space.selection == null) return;
            if (preview == .bytes and space.preview == .lines and self.bytes != null and
                std.mem.eql(u8, preview.bytes, self.bytes.?)) return;
            _ = self.document_generation.next();
            self.clearPreview();
            const position = self.preview_position;
            self.preview_position = null;
            switch (preview) {
                .failure => |err| {
                    self.language.deselect(&space.lsp);
                    if (self.definition_target != null) space.lsp.notice = .outside;
                    self.definition_target = null;
                    space.preview = switch (err) {
                        error.InvalidUtf8 => .invalid,
                        error.TooLarge => .oversized,
                        else => .failed,
                    };
                },
                .bytes => |bytes| {
                    const lines = self.indexLines(bytes) catch {
                        space.preview = .failed;
                        self.language.deselect(&space.lsp);
                        self.definition_target = null;
                        return;
                    };
                    self.bytes = bytes;
                    self.lines = lines;
                    update.preview = null;
                    space.preview = .{ .lines = lines };
                    self.refreshHighlights();
                    if (self.selected) |path| {
                        const ext = std.Io.Dir.path.extension(path);
                        if (std.ascii.eqlIgnoreCase(ext, ".md") or
                            std.ascii.eqlIgnoreCase(ext, ".markdown"))
                        {
                            self.markdown_doc = markdown.Document.init(self.allocator);
                            if (self.markdown_doc.?.replace(withoutBom(bytes))) {
                                space.markdown_doc = &self.markdown_doc.?;
                            } else |_| {
                                self.markdown_doc.?.deinit();
                                self.markdown_doc = null;
                                self.log.warn("app.workspace.markdown_unavailable", .{});
                            }
                        }
                    }
                    if (position) |point| space.jumpTo(point.line, point.column);
                },
            }
        }
    }

    pub fn afterFrame(ptr: *anyopaque) void {
        const self: *Workbench = @ptrCast(@alignCast(ptr));
        if (self.retired_config) |*old| old.deinit();
        self.retired_config = null;
        const picker = &self.shell.theme_picker;
        const page = &self.shell.preferences;
        var update_appearance = false;
        var locale_changed = false;
        if (picker.requested) |choice| {
            picker.requested = null;
            if (!picker.persist) {
                picker.choice = choice;
            } else if (picker.open) {
                self.saveTheme(choice.named);
            }
        }
        const icon_picker = &self.shell.icon_picker;
        if (icon_picker.requested) |choice| {
            icon_picker.requested = null;
            if (!icon_picker.persist) {
                icon_picker.choice = choice;
            } else if (icon_picker.open) {
                file_icons.save(self, choice.named);
            }
        }
        if (page.requested) |change| {
            page.requested = null;
            switch (change) {
                .theme => |choice| {
                    picker.choice = choice;
                },
                .density => |density| {
                    page.density = density;
                    update_appearance = true;
                },
                .locale => |locale| {
                    locale_changed = self.shell.locale != locale;
                    self.shell.locale = locale;
                },
                .icon_theme => |name| file_icons.save(self, name),
            }
        }
        if (self.applied_theme_name) |name| {
            update_appearance = update_appearance or !std.mem.eql(u8, name, picker.effectiveName());
        }
        if (update_appearance) settingsChanged(ptr);
        if (file_icons.sync(self)) self.window.waker().wake();
        if (update_appearance or locale_changed) self.window.waker().wake();
        if (locations.handle(self)) return;
        self.applyTerminalIntents();
        self.applyExtensionRequest();
        search_host.handle(self);
        const space = &self.shell.workspace;
        if (space.open_request == null) self.language.afterFrame(&space.lsp, self.languageContext());
        const requested = space.open_request orelse return;
        space.open_request = null;
        const position = self.shell.preview_position;
        self.shell.preview_position = null;
        self.openPreview(requested, null);
        if (space.preview == .loading) self.preview_position = position;
    }

    fn languageContext(self: *Workbench) lsp.Controller.Context {
        const space = &self.shell.workspace;
        return .{
            .gpa = self.allocator,
            .io = self.io,
            .waker = self.window.waker(),
            .root = self.workspace_path,
            .server = if (space.language_name) |name| self.config.languageServer(name) else null,
            .path = self.selected,
            .text = if (space.preview == .lines) withoutBom(self.bytes.?) else null,
            .generation = self.document_generation.value,
        };
    }

    fn readLanguage(self: *Workbench) void {
        const space = &self.shell.workspace;
        var storage: [32 * 1024]u8 = undefined;
        if (self.language.beforeFrame(&space.lsp, self.languageContext(), &storage)) |nav| {
            if (self.selected == null or !std.mem.eql(u8, self.selected.?, nav.path)) {
                self.openPreview(nav.path, nav.point);
                return;
            }
            self.definition_target = nav.point;
        }
        if (space.preview != .lines) return;
        const point = self.definition_target orelse return;
        self.definition_target = null;
        if (point.line >= space.preview.lines.len) {
            space.lsp.notice = .outside;
            return;
        }
        space.lsp.target = point;
        space.lsp.reveal = point.line;
        space.show_source = true;
    }

    /// Queues a workspace-relative preview on the current worker; copies the path.
    pub fn openPreview(self: *Workbench, requested: []const u8, target: ?lsp.Position) void {
        const space = &self.shell.workspace;
        const worker = self.worker orelse return;
        space.clearNavigation();
        self.preview_position = null;
        self.shell.path_notice = null;
        const path = self.allocator.dupe(u8, requested) catch {
            space.preview = .failed;
            self.log.err("app.workspace.select_failed", .{ .code = base.Code.out_of_memory });
            self.window.waker().wake();
            return;
        };
        const generation = self.generation.next();
        self.language.deselect(&space.lsp);
        self.definition_target = target;
        // Layout nodes can retain the selected path between frames. The document heading
        // takes a frame-owned copy, while preview bytes remain owned until the next build.
        if (self.selected) |old| self.allocator.free(old);
        self.selected = path;
        self.clearHighlights();
        space.selection = path;
        space.show_source = false;
        space.preview = .loading;
        self.shell.revealWorkspace();
        worker.select(path, generation) catch {
            space.preview = .failed;
            self.definition_target = null;
        };
        self.window.waker().wake();
    }

    /// Runs between frames, so the modal folder chooser never re-enters a frame build.
    fn applyExtensionRequest(self: *Workbench) void {
        const page = &self.shell.extensions;
        if (self.extensions == null) return;
        const request = page.requested orelse return;
        page.requested = null;
        const locale = self.shell.locale;
        var picked: ?[]u8 = null;
        defer if (picked) |path| self.allocator.free(path);
        if (request == .import) {
            picked = self.window.pickPath(self.allocator, locale.text(.ext_import_title), .folder) catch {
                self.log.warn("app.extensions.picker_failed", .{ .code = base.Code.unavailable });
                page.notice = locale.text(.ext_action_failed);
                self.window.waker().wake();
                return;
            };
            if (picked == null or self.window.closed) return;
        }
        self.changeExtension(request, picked);
    }

    fn saveTheme(self: *Workbench, name: []const u8) void {
        const picker = &self.shell.theme_picker;
        const dir = self.extensions.?.config.?; // Persistence requires an open configuration.
        const system = systemAppearance();
        const theme = self.config.projectNamedTheme(name).?;
        defer self.window.waker().wake();
        const next = settings.Config.saveTheme(self.allocator, self.io, dir, name, theme.appearance, system) catch {
            self.log.warn("app.theme.save_failed", .{ .code = base.Code.storage });
            picker.save_failed = true;
            picker.preview = name;
            return;
        };
        picker.choice = .configured;
        picker.open = false;
        self.replaceConfig(next);
    }

    /// Applies the same import path after the folder dialog or in a hidden-window check.
    pub fn changeExtension(
        self: *Workbench,
        request: @import("autocode_shell").extensions_page.Request,
        picked: ?[]const u8,
    ) void {
        const host = self.extensions orelse return;
        const page = &self.shell.extensions;
        const locale = self.shell.locale;
        defer self.window.waker().wake();
        if (request == .revoke_lsp) {
            self.language.revoke(&self.shell.workspace.lsp, self.allocator, self.io, request.revoke_lsp) catch {
                page.notice = locale.text(.lsp_failed);
                return;
            };
            page.notice = locale.text(.lsp_revoked);
            return;
        }
        const result = host.handle(page, locale, request, picked) orelse return;
        const next = result.config;
        const picker = &self.shell.theme_picker;
        const confirmed = picker.confirmedName();
        const icon_picker = &self.shell.icon_picker;
        const confirmed_icons = icon_picker.confirmedName();
        self.replaceConfig(next);
        // Discovering a previously unavailable configured theme is not confirmation.
        if (request == .import or request == .install) {
            if (!std.mem.eql(u8, confirmed, picker.confirmedName())) {
                picker.choice = .{ .named = confirmed };
                picker.rebindChoice();
                settingsChanged(self);
            }
            if (!std.mem.eql(u8, confirmed_icons, icon_picker.confirmedName())) {
                icon_picker.choice = .{ .named = confirmed_icons };
                icon_picker.rebindChoice();
                _ = file_icons.sync(self);
            }
        }
        if (page.notice == null) page.notice = locale.text(.ext_applied);
        if (result.theme) |theme| {
            const select = if (theme.has_colors) &self.shell.theme_picker else &self.shell.icon_picker;
            if (!theme.has_colors) self.shell.showProjectSidebar();
            if (!select.openPackage(theme.id())) page.notice = locale.text(.ext_themes_unavailable);
        }
    }

    /// Moves the new snapshot into the live slot and rebinds every borrowed consumer.
    pub fn replaceConfig(self: *Workbench, next: settings.Config) void {
        self.language.reset(&self.shell.workspace.lsp, self.allocator);
        const picker = &self.shell.theme_picker;
        const old = self.config;
        self.shell.settings_menu.bindings = next.keymap();
        picker.catalog = next.themeCatalog();
        picker.rebindChoice();
        picker.preview = null;
        picker.highlighted = null;
        picker.package_filter = null;
        const icon_picker = &self.shell.icon_picker;
        icon_picker.catalog = next.icon_catalog;
        icon_picker.rebindChoice();
        icon_picker.open = false;
        icon_picker.preview = null;
        icon_picker.highlighted = null;
        icon_picker.package_filter = null;
        self.shell.preferences.icon_themes = next.icon_catalog;
        // The current frame's accessibility tree can still borrow strings from the old slot.
        if (self.retired_config == null) {
            self.retired_config = old.*;
        } else {
            old.deinit();
        }
        old.* = next;
        self.refreshHighlights();
        settingsChanged(self);
    }

    fn applyTerminalIntents(self: *Workbench) void {
        const pane = self.shell.terminal orelse return;
        if (pane.start_requested) {
            pane.start_requested = false;
            if (self.terminal) |terminal| terminal.deinit();
            self.terminal = null;
            pane.text = "";
            pane.send_failed = false;
            self.terminal = Terminal.start(
                self.allocator,
                self.io,
                self.workspace_path,
                self.window.waker(),
            ) catch {
                pane.status = .failed;
                self.log.err("app.terminal.start_failed", .{ .code = base.Code.unavailable });
                self.window.waker().wake();
                return;
            };
            self.window.waker().wake();
        }
        if (pane.command_requested) {
            pane.command_requested = false;
            const terminal = self.terminal orelse return;
            pane.send_failed = false;
            if (terminal.send(pane.command.text())) {
                pane.command.setText("") catch unreachable; // Clearing valid text cannot allocate.
            } else |_| {
                pane.send_failed = true;
            }
            self.window.waker().wake();
        }
    }

    fn refreshHighlights(self: *Workbench) void {
        self.clearHighlights();
        const space = &self.shell.workspace;
        if (space.preview != .lines) return;
        const bytes = withoutBom(self.bytes orelse return);
        const path = self.selected orelse return;
        const entry = self.config.languages.match(path) orelse return;
        space.language_name = entry.definition.name;
        const query = entry.query orelse return;
        const spans = query.highlight(self.allocator, self.io, bytes) catch {
            self.log.warn("app.workspace.highlights_unavailable", .{});
            return;
        };
        self.highlights = spans;
        space.source = bytes;
        space.source_spans = spans;
    }

    fn clearHighlights(self: *Workbench) void {
        const space = &self.shell.workspace;
        space.language_name = null;
        space.source = "";
        space.source_spans = &.{};
        if (self.highlights) |spans| self.allocator.free(spans);
        self.highlights = null;
    }

    /// Clears parsed preview resources before replacing the source bytes or the project.
    pub fn clearPreview(self: *Workbench) void {
        self.shell.workspace.clearNavigation();
        self.clearHighlights();
        self.shell.workspace.markdown_doc = null;
        if (self.markdown_doc) |*doc| doc.deinit();
        self.markdown_doc = null;
        if (self.lines) |lines| self.allocator.free(lines);
        if (self.bytes) |bytes| self.allocator.free(bytes);
        self.lines = null;
        self.bytes = null;
    }

    fn indexLines(self: *Workbench, bytes: []const u8) std.mem.Allocator.Error![][]const u8 {
        const content = withoutBom(bytes);
        const lines = try self.allocator.alloc([]const u8, if (content.len == 0) 0 else 1 + std.mem.count(u8, content, "\n"));
        var parts = std.mem.splitScalar(u8, content, '\n');
        for (lines) |*line| line.* = std.mem.trimEnd(u8, parts.next().?, "\r");
        return lines;
    }
};

fn withoutBom(bytes: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes;
}
