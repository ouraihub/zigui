//! Project tree projection: Autocode's project_panel and util::paths behavior, over immutable entries.
const std = @import("std");
const Entry = @import("autocode_project_contract").Entry;
const E = @import("autocode_settings_contract").editor;
const P = E.panels;
const patterns = @import("autocode_project_patterns");

pub const Options = struct {
    hide_root: bool,
    hide_ignored: bool,
    hidden: []const []const u8,
    compact: bool,
    mode: P.ProjectSortMode,
    order: P.ProjectSortOrder,

    pub fn read(settings: *const E.Settings) Options {
        return .{
            .hide_root = settings.flag(.project_panel_hide_root, null),
            .hide_ignored = settings.flag(.project_panel_hide_gitignore, null),
            .hidden = if (settings.flag(.project_panel_hide_hidden, null)) settings.get(.hidden_files, null).?.names else &.{},
            .compact = settings.flag(.project_panel_auto_fold_dirs, null),
            .mode = settings.choice(P.ProjectSortMode, .project_panel_sort_mode, null),
            .order = settings.choice(P.ProjectSortOrder, .project_panel_sort_order, null),
        };
    }

    /// Compare by value hash, never dereferencing the previous settings snapshot.
    pub fn key(opts: Options) u64 {
        var hash = std.hash.Wyhash.init(0);
        hash.update(&.{ @intFromBool(opts.hide_root), @intFromBool(opts.hide_ignored), @intFromBool(opts.compact), @backingInt(opts.mode), @backingInt(opts.order) });
        for (opts.hidden) |pattern| {
            hash.update(std.mem.asBytes(&pattern.len));
            hash.update(pattern);
        }
        return hash.final();
    }

    pub fn excluded(opts: Options, entry: Entry) bool {
        return (opts.hide_ignored and entry.ignored) or patterns.any(opts.hidden, entry.relative_path);
    }
};

pub const Expanded = std.StringHashMapUnmanaged(void);
pub const Row = struct {
    index: usize,
    head: usize,
    depth: usize,
    parent: ?usize,

    pub fn label(row: Row, entries: []const Entry, root_name: []const u8) []const u8 {
        const entry = entries[row.index];
        if (entry.id.len == 0) return if (entry.name.len > 0) entry.name else root_name;
        if (row.head == row.index) return entry.name;
        const head = entries[row.head];
        return entry.relative_path[head.relative_path.len - head.name.len ..];
    }
};

pub fn build(rows: *std.ArrayList(Row), gpa: std.mem.Allocator, scratch: std.mem.Allocator, entries: []const Entry, expanded: *const Expanded, root_closed: bool, opts: Options) void {
    rows.clearRetainingCapacity();
    if (entries.len == 0) return;
    rows.ensureTotalCapacity(gpa, entries.len) catch oom();
    const offsets = scratch.alloc(usize, entries.len + 2) catch oom();
    @memset(offsets, 0);
    for (entries) |entry| offsets[bucket(entry) + 1] += 1;
    for (offsets[1..], offsets[0 .. offsets.len - 1]) |*next, prev| next.* += prev;
    const cursors = scratch.dupe(usize, offsets[0 .. offsets.len - 1]) catch oom();
    const children = scratch.alloc(usize, entries.len) catch oom();
    for (entries, 0..) |entry, index| {
        const slot = &cursors[bucket(entry)];
        children[slot.*] = index;
        slot.* += 1;
    }
    const model: Model = .{ .entries = entries, .options = opts };
    const traversal: Traversal = .{ .model = model, .offsets = offsets, .children = children, .expanded = expanded, .root_closed = root_closed };
    traversal.appendChildren(rows, null, 0, null);
}

fn bucket(entry: Entry) usize {
    return if (entry.parent) |parent| @as(usize, parent) + 1 else 0;
}

fn isRoot(entry: Entry) bool {
    return entry.parent == null and entry.id.len == 0 and entry.kind == .directory;
}

const Traversal = struct {
    model: Model,
    offsets: []const usize,
    children: []usize,
    expanded: *const Expanded,
    root_closed: bool,

    fn childrenOf(self: Traversal, index: usize) []usize {
        return self.children[self.offsets[index + 1]..self.offsets[index + 2]];
    }

    fn append(self: Traversal, rows: *std.ArrayList(Row), head: usize, depth: usize, parent: ?usize) void {
        const entries = self.model.entries;
        const opts = self.model.options;
        const root = isRoot(entries[head]);
        if (opts.excluded(entries[head])) return;
        if (root and opts.hide_root) {
            self.appendChildren(rows, head, depth, parent);
            return;
        }
        var index = head;
        if (!root and opts.compact) while (entries[index].kind == .directory and !entries[index].lazy) {
            const kids = self.childrenOf(index);
            if (kids.len != 1 or entries[kids[0]].kind != .directory or opts.excluded(entries[kids[0]])) break;
            index = kids[0];
        };
        const entry = entries[index];
        const row_index = rows.items.len;
        rows.appendAssumeCapacity(.{ .index = index, .head = head, .depth = depth, .parent = parent });
        if (entry.kind == .file or entry.lazy or (if (root) self.root_closed else !self.expanded.contains(entry.id))) return;
        self.appendChildren(rows, index, depth + 1, row_index);
    }

    fn appendChildren(self: Traversal, rows: *std.ArrayList(Row), index: ?usize, depth: usize, parent: ?usize) void {
        const kids = if (index) |i| self.childrenOf(i) else self.children[0..self.offsets[1]];
        std.mem.sortUnstable(usize, kids, self.model, Model.less);
        for (kids) |child| self.append(rows, child, depth, parent);
    }
};

const Model = struct {
    entries: []const Entry,
    options: Options,

    fn less(self: Model, ai: usize, bi: usize) bool {
        const a = self.entries[ai];
        const b = self.entries[bi];
        const mode = self.options.mode;
        const order = self.options.order;
        if (mode != .mixed and a.kind != b.kind) return if (mode == .directories_first) a.kind == .directory else a.kind == .file;
        const x = fileParts(a);
        const y = fileParts(b);
        const name = if (order == .unicode) std.mem.order(u8, x.stem, y.stem) else cmpNatural(x.stem, y.stem);
        const groups = std.math.order(caseGroup(x.stem, order), caseGroup(y.stem, order));
        if (groups != .eq) return groups == .lt;
        if (name != .eq) return name == .lt;
        if (mode == .mixed and a.kind != b.kind) return a.kind == .directory;
        if (mode == .directories_first and order != .unicode) {
            const lower_first = std.mem.order(u8, y.stem, x.stem);
            if (lower_first != .eq) return lower_first == .lt;
        }
        const extension = if (order == .unicode) std.mem.order(u8, x.ext, y.ext) else std.ascii.orderIgnoreCase(x.ext, y.ext);
        if (extension != .eq) return extension == .lt;
        return if (order == .unicode) std.mem.lessThan(u8, a.name, b.name) else std.mem.lessThan(u8, b.name, a.name);
    }
};

fn fileParts(entry: Entry) struct { stem: []const u8, ext: []const u8 } {
    if (entry.kind == .file) if (std.mem.lastIndexOfScalar(u8, entry.name, '.')) |dot| {
        if (dot != 0) return .{ .stem = entry.name[0..dot], .ext = entry.name[dot + 1 ..] };
    };
    return .{ .stem = entry.name, .ext = "" };
}

fn caseGroup(name: []const u8, order: P.ProjectSortOrder) u8 {
    if (name.len == 0) return 0;
    return @intFromBool(switch (order) {
        .upper => std.ascii.isLower(name[0]),
        .lower => std.ascii.isUpper(name[0]),
        else => false,
    });
}

fn cmpNatural(left: []const u8, right: []const u8) std.math.Order {
    var a = left;
    var b = right;
    while (a.len > 0 and b.len > 0) {
        if (std.ascii.isDigit(a[0]) and std.ascii.isDigit(b[0])) {
            const n = digitRun(a);
            const m = digitRun(b);
            const av = std.mem.trimStart(u8, a[0..n], "0");
            const bv = std.mem.trimStart(u8, b[0..m], "0");
            const size = std.math.order(av.len, bv.len);
            if (size != .eq) return size;
            const digits = std.mem.order(u8, av, bv);
            if (digits != .eq) return digits;
            if (n != m) return std.math.order(n, m);
            a = a[n..];
            b = b[m..];
        } else {
            const letter = std.math.order(std.ascii.toLower(a[0]), std.ascii.toLower(b[0]));
            if (letter != .eq) return letter;
            a = a[1..];
            b = b[1..];
        }
    }
    return std.math.order(a.len, b.len);
}

fn digitRun(bytes: []const u8) usize {
    var i: usize = 0;
    while (i < bytes.len and std.ascii.isDigit(bytes[i])) : (i += 1) {}
    return i;
}

fn oom() noreturn {
    @panic("workspace tree: out of memory");
}
