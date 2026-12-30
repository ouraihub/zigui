//! Model picker rows, source defaults, identity and favorites filtering.
const std = @import("std");
const Id = @import("zigui_ui").Id;
const events = @import("autocode_agent_events");
const Locale = @import("autocode_i18n").Locale;
const Provider = @import("zigui_model_services_view").catalog.Provider;
const Icons = @import("../../workspace/file_icons.zig").Icons;
const eql = std.mem.eql;
/// Catalogs, names and model choices are borrowed for the current frame.
pub const Props = struct {
    locale: Locale,
    backend: events.Backend,
    icons: Icons = .{},
    native: events.Catalog = .idle,
    managed: ?Provider = null,
    selection: ?events.ModelChoice = null,
    effort: ?events.Effort = null,
    permission: events.OmpPermission = .ask,
    deny_requests: bool = false,
    permission_locked: bool = false,
    favorites: []const events.ModelChoice = &.{},
    disabled: bool = false,
    compact: bool = false,
};

/// Display label and reasoning mask for a selectable model or the default choice.
pub const Row = struct {
    choice: ?events.ModelChoice,
    label: []const u8,
    efforts: u8 = 0,

    /// Stable across filtering, including identical names from different providers.
    pub fn key(r: Row) Id {
        const choice = r.choice orelse return 1;
        const provider = choice.provider orelse return std.hash.Wyhash.hash(2, choice.id);
        var h = std.hash.Wyhash.init(3);
        const provider_len = provider.len;
        h.update(std.mem.asBytes(&provider_len));
        h.update(provider);
        h.update(choice.id);
        return h.final();
    }
};

/// An embedded session must stay bound to a usable managed chat source.
pub fn sessionSource(backend: ?events.Backend, id: ?u32, providers: []const Provider) ?Provider {
    const source = id orelse return null;
    for (providers) |p| {
        if (p.id != source) continue;
        if (backend != .embedded) return p;
        if (source == 0) return null;
        if (!p.enabled or p.lines.len == 0 or p.enabledKeyCount() == 0) return null;
        for (p.models) |model| if (model.settings.purpose == .chat) return p;
        return null;
    }
    return null;
}

/// Resolve the trigger label and supported efforts from the current source.
pub fn selectedRow(p: Props) ?Row {
    if (p.managed) |provider| {
        for (provider.models) |r| {
            if (r.settings.purpose != .chat) continue;
            const row = managedRow(r);
            if (p.selection == null or same(p.selection, row.choice)) return row;
        }
    } else if (p.backend == .omp and p.native == .ready) {
        for (p.native.ready) |r| {
            const row = nativeRow(r);
            if (same(p.selection, row.choice)) return row;
        }
    }
    return null;
}

fn managedRow(r: @import("zigui_model_services_view").catalog.Model) Row {
    return .{
        .choice = .{ .id = r.id },
        .label = if (r.settings.name.len != 0) r.settings.name else r.id,
        .efforts = if (r.settings.reasoning) r.settings.efforts else 0,
    };
}

fn nativeRow(r: events.Model) Row {
    return .{
        .choice = .{ .id = r.id, .provider = r.provider },
        .label = if (r.label.len != 0) r.label else r.id,
        .efforts = r.efforts,
    };
}

/// Return rows in display order, using frame memory and borrowing catalog strings.
pub fn matchingRows(
    allocator: std.mem.Allocator,
    p: Props,
    search: []const u8,
    only_favorites: bool,
) std.ArrayList(Row) {
    const query = std.mem.trim(u8, search, " \t\r\n");
    var rows: std.ArrayList(Row) = .empty;
    if (p.backend == .embedded and p.managed == null) return rows;
    const label: []const u8 = if (p.managed != null)
        (if (p.locale == .zh_cn) "来源默认" else "Source default")
    else
        (if (p.locale == .zh_cn) "引擎默认" else "Engine default");
    addRow(allocator, only_favorites, p, &rows, .{
        .choice = null,
        .label = label,
    }, query);
    if (p.managed) |provider| {
        for (provider.models) |r| if (r.settings.purpose == .chat) {
            addRow(allocator, only_favorites, p, &rows, managedRow(r), query);
        };
    } else if (p.backend == .omp and p.native == .ready) {
        for (p.native.ready) |r| {
            addRow(allocator, only_favorites, p, &rows, nativeRow(r), query);
        }
    }
    return rows;
}

fn addRow(
    allocator: std.mem.Allocator,
    only_favorites: bool,
    p: Props,
    rows: *std.ArrayList(Row),
    r: Row,
    query: []const u8,
) void {
    if (only_favorites and (r.choice == null or !favorite(p, r.choice.?))) return;
    if (!contains(r.label, query)) {
        const choice = r.choice orelse return;
        if (!contains(choice.id, query) and !contains(choice.provider orelse "", query)) return;
    }
    rows.append(allocator, r) catch @panic("model picker: out of memory");
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    if (needle.len == 0) return true;
    for (0..(haystack.len - needle.len + 1)) |i| {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

/// Favorites use the same source-specific identity as the current selection.
pub fn favorite(p: Props, choice: events.ModelChoice) bool {
    for (p.favorites) |entry| if (same(entry, choice)) return true;
    return false;
}

/// Compare both provider and model ID, treating two defaults as equal.
pub fn same(a: ?events.ModelChoice, b: ?events.ModelChoice) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    if (!eql(u8, x.id, y.id)) return false;
    const provider = x.provider orelse return y.provider == null;
    return eql(u8, provider, y.provider orelse return false);
}

test "Embedded rejects missing or unusable sources even with a native catalog" {
    const t = std.testing;
    var provider: Provider = .{
        .id = 7,
        .name = "Managed",
        .enabled = true,
        .lines = &.{"https://example.invalid"},
        .keys = &.{.{ .id = 1 }},
        .models = &.{.{ .id = "image", .settings = .{ .purpose = .image } }},
    };
    try t.expect(sessionSource(.embedded, 7, &.{provider}) == null);
    provider.models = &.{.{ .id = "chat" }};
    try t.expect(sessionSource(.embedded, 8, &.{provider}) == null);
    provider.keys = &.{.{ .id = 1, .enabled = false }};
    try t.expect(sessionSource(.embedded, 7, &.{provider}) == null);
    const props: Props = .{
        .locale = .en,
        .backend = .embedded,
        .native = .{ .ready = &.{.{ .id = "chat", .provider = "native", .label = "Native" }} },
        .selection = .{ .id = "chat", .provider = "native" },
    };
    try t.expect(selectedRow(props) == null);
    var rows = matchingRows(t.allocator, props, "", false);
    defer rows.deinit(t.allocator);
    try t.expect(rows.items.len == 0);
}

test "managed default and explicit selection are chat-only" {
    const t = std.testing;
    var props: Props = .{
        .locale = .en,
        .backend = .dsh,
        .managed = .{ .id = 9, .name = "Example", .models = &.{
            .{ .id = "image", .settings = .{ .purpose = .image } },
            .{ .id = "chat", .settings = .{ .name = "First Chat" } },
        } },
    };
    try t.expectEqualStrings("First Chat", selectedRow(props).?.label);
    props.selection = .{ .id = "image" };
    try t.expect(selectedRow(props) == null);
    props.selection = .{ .id = "chat", .provider = "Example" };
    try t.expect(selectedRow(props) == null);
}
