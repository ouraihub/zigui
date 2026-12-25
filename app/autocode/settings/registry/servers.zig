//! Launch candidates from enabled packages, with user settings projected on demand.
const std = @import("std");
const extensions = @import("autocode_extensions");
const declarations = extensions.manifest.language_servers;
const server_settings = @import("server_settings.zig");
const Allocator = std.mem.Allocator;

pub const Definition = declarations.Definition;
pub const Resolved = struct {
    definition: *const Definition,
    language_id: []const u8,
    /// User binary override, if any. Otherwise the host resolves `definition.command`.
    path: ?[]const u8,
    args: []const []const u8,
    configuration: ?std.json.Value,
    initialization_options: ?std.json.Value,
};

/// Borrows parsed manifests from the immutable config arena.
pub const Registry = struct {
    entries: []const *const Definition = &.{},

    /// `prepared` is true only for packages already checked under the inventory lock.
    pub fn collect(
        arena: Allocator,
        gpa: Allocator,
        packs: []const extensions.Package,
        comptime prepared: bool,
    ) Allocator.Error!Registry {
        var count: usize = 0;
        for (packs) |pack| count += pack.manifest.language_servers.len;
        if (count == 0) return .{};

        const entries = try arena.alloc(*const Definition, count);
        var len: usize = 0;
        for (packs) |pack| for (pack.manifest.language_servers) |*server| {
            entries[len] = server;
            len += 1;
        };
        if (prepared) return .{ .entries = entries };
        var names: declarations.Names = .{};
        defer names.deinit(gpa);
        for (entries) |server| {
            if (!try names.admit(gpa, server)) {
                // Normal publication rejects conflicts. Recover deterministically from an
                // externally edited inventory without changing the surviving match order.
                return .{ .entries = try recover(gpa, entries) };
            }
        }
        return .{ .entries = entries };
    }

    /// Explicit IDs are tried in order; `...` inserts the remaining defaults.
    pub fn resolve(self: Registry, settings: server_settings.Settings, language_name: []const u8, names: []const []const u8) ?Resolved {
        const server = self.select(language_name, names) orelse return null;
        return project(settings, server, language_name);
    }

    fn select(self: Registry, language_name: []const u8, names: []const []const u8) ?*const Definition {
        for (names) |name| {
            if (name.len == 0 or name[0] == '!') continue;
            const defaults = std.mem.eql(u8, name, "...");
            for (self.entries) |server| {
                if (server.languageId(language_name).len == 0) continue;
                for (names) |entry| {
                    if (entry.len > 1 and entry[0] == '!' and std.mem.eql(u8, entry[1..], server.id)) break;
                    if (defaults and std.mem.eql(u8, entry, server.id)) break;
                } else if (defaults or std.mem.eql(u8, name, server.id)) return server;
            }
        }
        return null;
    }

    fn project(settings: server_settings.Settings, server: *const Definition, language_name: []const u8) Resolved {
        const user = settings.get(server.settings_key);
        return .{
            .definition = server,
            .language_id = server.languageId(language_name),
            .path = user.path,
            .args = user.args orelse server.args,
            .configuration = user.configuration,
            .initialization_options = user.initialization_options orelse server.initialization_options,
        };
    }
};

fn recover(gpa: Allocator, entries: []*const Definition) Allocator.Error![]const *const Definition {
    const Ranked = struct {
        index: usize,
        server: *const Definition,
        shadowed: bool = false,

        fn byPackage(_: void, a: @This(), b: @This()) bool {
            return std.mem.lessThan(u8, a.server.source_id, b.server.source_id);
        }

        fn byIndex(_: void, a: @This(), b: @This()) bool {
            return a.index < b.index;
        }
    };
    const ordered = try gpa.alloc(Ranked, entries.len);
    defer gpa.free(ordered);
    for (ordered, entries, 0..) |*item, server, index| item.* = .{ .index = index, .server = server };
    std.mem.sort(Ranked, ordered, {}, Ranked.byPackage);
    var names: declarations.Names = .{};
    defer names.deinit(gpa);
    for (ordered) |*item| item.shadowed = !try names.admit(gpa, item.server);
    std.mem.sortUnstable(Ranked, ordered, {}, Ranked.byIndex);
    var len: usize = 0;
    for (ordered) |item| {
        if (item.shadowed) continue;
        entries[len] = item.server;
        len += 1;
    }
    return entries[0..len];
}
