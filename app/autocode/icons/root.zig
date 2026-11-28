//! Icon themes (Zed `IconThemeFamilyContent`) and the file and folder icon lookup used by the
//! project tree and tabs. Paths name resources relative to the contributing package root.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Appearance = enum { light, dark };

pub const Pair = struct { collapsed: ?[]const u8 = null, expanded: ?[]const u8 = null };

/// One theme variant. Strings borrow the arena that parsed it.
pub const Theme = struct {
    name: []const u8,
    appearance: Appearance,
    /// Contributing extension id; null for the built-in fallback.
    package_id: ?[]const u8 = null,
    directory: Pair = .{},
    chevron: Pair = .{},
    named_directories: std.StringHashMapUnmanaged(Pair) = .empty,
    stems: std.StringHashMapUnmanaged([]const u8) = .empty,
    suffixes: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Icon key → package-relative resource path.
    files: std.StringHashMapUnmanaged([]const u8) = .empty,
};

pub const Error = Allocator.Error || error{InvalidIconTheme};

pub const max_variants = 16;
pub const max_entries = 8192;

/// Parses an icon theme family. Every referenced key must exist in `file_icons`, and every
/// path must be a plain relative path; resources are checked separately by the caller.
pub fn parseFamily(arena: Allocator, root: Value, package_id: ?[]const u8) Error![]Theme {
    const list = field(root, "themes") orelse return error.InvalidIconTheme;
    if (list != .array or list.array.items.len == 0 or list.array.items.len > max_variants)
        return error.InvalidIconTheme;
    const out = try arena.alloc(Theme, list.array.items.len);
    for (list.array.items, out) |variant, *theme| {
        theme.* = .{
            .name = try text(field(variant, "name")),
            .appearance = blk: {
                const a = try text(field(variant, "appearance"));
                break :blk std.meta.stringToEnum(Appearance, a) orelse return error.InvalidIconTheme;
            },
            .package_id = package_id,
        };
        if (field(variant, "directory_icons")) |v| theme.directory = try pair(v);
        if (field(variant, "chevron_icons")) |v| theme.chevron = try pair(v);
        if (field(variant, "named_directory_icons")) |v| {
            var it = (try object(v)).iterator();
            while (it.next()) |e| try theme.named_directories.put(arena, e.key_ptr.*, try pair(e.value_ptr.*));
        }
        try strings(arena, field(variant, "file_stems"), &theme.stems);
        try strings(arena, field(variant, "file_suffixes"), &theme.suffixes);
        if (field(variant, "file_icons")) |v| {
            var it = (try object(v)).iterator();
            while (it.next()) |e| {
                const p = try resource(field(e.value_ptr.*, "path"));
                try theme.files.put(arena, e.key_ptr.*, p);
            }
        }
        if (theme.files.count() + theme.stems.count() + theme.suffixes.count() +
            theme.named_directories.count() > max_entries) return error.InvalidIconTheme;
        for ([_]*std.StringHashMapUnmanaged([]const u8){ &theme.stems, &theme.suffixes }) |map| {
            var it = map.valueIterator();
            while (it.next()) |key| if (!theme.files.contains(key.*)) return error.InvalidIconTheme;
        }
    }
    return out;
}

/// Every resource path a theme references, for import validation.
pub fn resources(arena: Allocator, theme: *const Theme) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var files = theme.files.valueIterator();
    while (files.next()) |p| try out.append(arena, p.*);
    for ([_]Pair{ theme.directory, theme.chevron }) |p| {
        if (p.collapsed) |v| try out.append(arena, v);
        if (p.expanded) |v| try out.append(arena, v);
    }
    var dirs = theme.named_directories.valueIterator();
    while (dirs.next()) |p| {
        if (p.collapsed) |v| try out.append(arena, v);
        if (p.expanded) |v| try out.append(arena, v);
    }
    return out.items;
}

/// A resolved icon: the theme that supplied it (for resource lookup) and its path.
pub const Icon = struct { theme: *const Theme, path: []const u8 };

/// Rust `FileIcons::get_icon`: the active theme first, then `fallback`, for each step:
/// whole name, each suffix after a dot, multi-part extension, extension or hidden name,
/// plain extension, then the `default` key.
pub fn fileIcon(active: *const Theme, fallback: ?*const Theme, name: []const u8) ?Icon {
    const r: Resolver = .{ .active = active, .fallback = fallback };
    if (r.lookup(name)) |icon| return icon;
    var rest = name;
    while (std.mem.indexOfScalar(u8, rest, '.')) |dot| {
        rest = rest[dot + 1 ..];
        if (r.lookup(rest)) |icon| return icon;
    }
    if (multipleExtensions(name)) |multi| if (r.lookup(multi)) |icon| return icon;
    if (extensionOrHidden(name)) |ext| if (r.lookup(ext)) |icon| return icon;
    if (extension(name)) |ext| if (r.lookup(ext)) |icon| return icon;
    return r.byKey("default");
}

/// Rust `get_folder_icon`: named folders in the active theme, then the fallback's, then the
/// generic folder icon in either.
pub fn folderIcon(active: *const Theme, fallback: ?*const Theme, name: []const u8, expanded: bool) ?Icon {
    const trimmed = std.mem.trim(u8, name, " \t");
    if (trimmed.len != 0) {
        for ([_]?*const Theme{ active, fallback }) |maybe| {
            const theme = maybe orelse continue;
            if (theme.named_directories.get(trimmed)) |p| if (pick(p, expanded)) |path|
                return .{ .theme = theme, .path = path };
        }
    }
    for ([_]?*const Theme{ active, fallback }) |maybe| {
        const theme = maybe orelse continue;
        if (pick(theme.directory, expanded)) |path| return .{ .theme = theme, .path = path };
    }
    return null;
}

pub fn chevronIcon(active: *const Theme, fallback: ?*const Theme, expanded: bool) ?Icon {
    for ([_]?*const Theme{ active, fallback }) |maybe| {
        const theme = maybe orelse continue;
        if (pick(theme.chevron, expanded)) |path| return .{ .theme = theme, .path = path };
    }
    return null;
}

const Resolver = struct {
    active: *const Theme,
    fallback: ?*const Theme,

    fn lookup(r: Resolver, suffix: []const u8) ?Icon {
        const fallback = r.fallback;
        const key = r.active.stems.get(suffix) orelse
            (if (fallback) |f| f.stems.get(suffix) else null) orelse
            r.active.suffixes.get(suffix) orelse
            (if (fallback) |f| f.suffixes.get(suffix) else null) orelse return null;
        return r.byKey(key);
    }

    fn byKey(r: Resolver, key: []const u8) ?Icon {
        if (r.active.files.get(key)) |p| return .{ .theme = r.active, .path = p };
        const f = r.fallback orelse return null;
        if (f.files.get(key)) |p| return .{ .theme = f, .path = p };
        return null;
    }
};

fn pick(p: Pair, expanded: bool) ?[]const u8 {
    return if (expanded) p.expanded else p.collapsed;
}

/// `Component.stories.tsx` → `stories.tsx`; null with fewer than two dots.
fn multipleExtensions(name: []const u8) ?[]const u8 {
    const first = std.mem.indexOfScalar(u8, name, '.') orelse return null;
    const rest = name[first + 1 ..];
    if (std.mem.indexOfScalar(u8, rest, '.') == null) return null;
    return rest;
}

/// `.zshrc` → `zshrc`; otherwise the extension, or the whole stem without one.
fn extensionOrHidden(name: []const u8) ?[]const u8 {
    if (name.len > 1 and name[0] == '.') return name[1..];
    return extension(name) orelse name;
}

/// The text after the last dot, as `Path::extension` (none for a leading-dot-only name).
fn extension(name: []const u8) ?[]const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return null;
    if (dot == 0 or dot + 1 == name.len) return null;
    return name[dot + 1 ..];
}

fn field(v: Value, key: []const u8) ?Value {
    return if (v == .object) v.object.get(key) else null;
}

fn object(v: Value) Error!std.json.ObjectMap {
    return if (v == .object) v.object else error.InvalidIconTheme;
}

fn text(v: ?Value) Error![]const u8 {
    const s = v orelse return error.InvalidIconTheme;
    if (s != .string or s.string.len == 0 or s.string.len > 256) return error.InvalidIconTheme;
    return s.string;
}

fn resource(v: ?Value) Error![]const u8 {
    const p = try text(v);
    if (!relativePath(if (std.mem.startsWith(u8, p, "./")) p[2..] else p))
        return error.InvalidIconTheme;
    return p;
}

/// A package-relative path: `/`-separated, no drive, root, `..`, empty or dot segments.
pub fn relativePath(p: []const u8) bool {
    if (p.len == 0 or p.len > 256 or p[0] == '/' or std.mem.indexOfAny(u8, p, "\\:\x00") != null)
        return false;
    var parts = std.mem.splitScalar(u8, p, '/');
    var depth: usize = 0;
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        depth += 1;
    }
    return depth <= 8;
}

fn pair(v: Value) Error!Pair {
    _ = try object(v);
    return .{
        .collapsed = try optionalResource(field(v, "collapsed")),
        .expanded = try optionalResource(field(v, "expanded")),
    };
}

fn optionalResource(v: ?Value) Error!?[]const u8 {
    const value = v orelse return null;
    return if (value == .null) null else try resource(value);
}

fn strings(arena: Allocator, v: ?Value, out: *std.StringHashMapUnmanaged([]const u8)) Error!void {
    const map = v orelse return;
    var it = (try object(map)).iterator();
    while (it.next()) |e| try out.put(arena, e.key_ptr.*, try text(e.value_ptr.*));
}

test {
    _ = @import("icons_test.zig");
}
