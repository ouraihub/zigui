//! Executes extension page requests between frames and keeps the page's row snapshot.
const std = @import("std");
const extensions = @import("autocode_extensions");
const settings = @import("autocode_settings");
const page_mod = @import("autocode_shell").extensions_page;
const Locale = @import("autocode_i18n").Locale;
const registry = extensions.registry;
const Allocator = std.mem.Allocator;
const bundled = @import("extension_catalog.zig").bundled;
const inventory = @import("extension_rows.zig");

pub const Host = struct {
    gpa: Allocator,
    io: std.Io,
    /// Borrowed Zig config directory; null disables management.
    config: ?std.Io.Dir,
    /// Absolute package paths owned by the caller's startup arena.
    bundled_paths: [bundled.len]?[]const u8 = @splat(null),
    /// Keeps the last rendered frame's row strings alive across refresh.
    previous: std.heap.ArenaAllocator,
    /// Owns `rows` and `notice`; replaced on every refresh.
    arena: std.heap.ArenaAllocator,

    pub fn init(gpa: Allocator, io: std.Io, config: ?std.Io.Dir) Host {
        return .{
            .gpa = gpa,
            .io = io,
            .config = config,
            .previous = .init(gpa),
            .arena = .init(gpa),
        };
    }

    pub fn deinit(self: *Host) void {
        self.previous.deinit();
        self.arena.deinit();
    }

    /// Discovers only catalog entries pinned by this release.
    pub fn discoverCatalog(self: *Host, arena: Allocator, exe_dir: std.Io.Dir) !void {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try exe_dir.realPath(self.io, &buffer);
        for (bundled, &self.bundled_paths) |item, *path| {
            const relative = try std.fs.path.join(arena, &.{ "catalog", item.row.id });
            const info = exe_dir.statFile(self.io, relative, .{ .follow_symlinks = false }) catch |err|
                switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
            if (info.kind == .directory)
                path.* = try std.fs.path.join(arena, &.{ buffer[0..len], relative });
        }
    }

    /// Rebuilds the page rows from the published inventory.
    pub fn refresh(self: *Host, page: *page_mod.Page, locale: Locale) void {
        self.resetPage(page);
        const dir = self.config orelse return;
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const items = registry.snapshot(scratch.allocator(), self.io, dir) catch |err| {
            page.notice = self.message(locale, .ext_list_failed, @errorName(err));
            return;
        };
        self.projectRows(page, locale, items);
    }

    /// Use the same verified inventory as the startup configuration. No I/O.
    pub fn projectStartup(self: *Host, page: *page_mod.Page, locale: Locale, config: *const settings.Config) void {
        self.resetPage(page);
        if (!page.unavailable) self.projectRows(page, locale, config.loaded_extensions);
    }

    fn resetPage(self: *Host, page: *page_mod.Page) void {
        std.mem.swap(std.heap.ArenaAllocator, &self.previous, &self.arena);
        _ = self.arena.reset(.retain_capacity);
        page.rows = &.{};
        page.notice = null;
        page.confirm = null;
        page.unavailable = self.config == null;
    }

    fn projectRows(self: *Host, page: *page_mod.Page, locale: Locale, items: []const registry.Installed) void {
        page.rows = inventory.build(self.arena.allocator(), items, &self.bundled_paths) catch |err| {
            page.notice = self.message(locale, .ext_list_failed, @errorName(err));
            return;
        };
    }

    /// Runs `page.requested`, if any. `picked` is the folder chosen for an import, already
    /// owned by the caller; null cancels an import. The caller owns the committed config.
    pub fn handle(
        self: *Host,
        page: *page_mod.Page,
        locale: Locale,
        request: page_mod.Request,
        picked: ?[]const u8,
    ) ?struct { theme: ?registry.InstalledTheme, config: settings.Config } {
        const dir = self.config orelse return null;
        var theme: ?registry.InstalledTheme = null;
        const action: registry.Action = switch (request) {
            .import => .{ .install = .{ .path = picked orelse return null, .theme = &theme } },
            .install => |id| blk: {
                for (bundled, self.bundled_paths) |item, path| {
                    if (!std.mem.eql(u8, id, item.row.id)) continue;
                    break :blk .{ .install = .{
                        .path = path orelse return null,
                        .expected_digest = item.digest,
                        .theme = &theme,
                    } };
                }
                return null;
            },
            .enable => |id| .{ .enable = id },
            .disable => |id| .{ .disable = id },
            .uninstall => |id| .{ .uninstall = id },
            .reimport => |id| .{ .reinstall = id },
            .revoke_lsp => return null, // The workbench owns process grants and sessions.
        };
        // Ids borrow the old rows; the change finishes before refresh resets their arena.
        const result = settings.Config.changeExtensions(self.gpa, self.io, dir, action);
        self.refresh(page, locale);
        if (result) |config| return .{ .theme = theme, .config = config } else |err| {
            page.notice = switch (err) {
                error.PackageDigestMismatch => locale.text(.ext_catalog_integrity),
                error.Busy => locale.text(.ext_busy),
                else => self.message(locale, .ext_action_failed, @errorName(err)),
            };
            return null;
        }
    }

    fn message(self: *Host, locale: Locale, prefix: @import("autocode_i18n").Message, detail: []const u8) []const u8 {
        return std.mem.concat(self.arena.allocator(), u8, &.{ locale.text(prefix), detail }) catch
            locale.text(prefix);
    }
};

test {
    _ = @import("extension_host_test.zig");
    _ = @import("extension_query_test.zig");
    _ = @import("extension_language_test.zig");
}
