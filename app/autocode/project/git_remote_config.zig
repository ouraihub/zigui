//! Reads `.git/HEAD` and the local `.git/config` into a Fetch / Push plan. Read-only; includes are
//! not followed (git resolves them itself when it runs).
const std = @import("std");
const git_remote = @import("autocode_project_contract").git_remote;
const git = @import("git.zig");
const history = @import("git_history.zig");
const validBranch = @import("git_write_fs.zig").validBranch;
const Model = @import("root.zig").Model;

const Allocator = std.mem.Allocator;
pub const Plan = git_remote.Plan;
pub const Error = git.Error || error{NotRepository};

const max_config = 256 * 1024;
const max_value = 4 * 1024;
const max_remotes = 64;

pub fn plan(model: *Model, allocator: Allocator) Error!Plan {
    const dir = try history.openRepo(model.io, model.root);
    defer dir.close(model.io);
    const head = try git.readOptional(allocator, model.io, dir, "HEAD", 4096);
    defer if (head) |bytes| allocator.free(bytes);
    return read(allocator, model.io, dir, head orelse "");
}

pub fn read(allocator: Allocator, io: std.Io, dir: std.Io.Dir, head: []const u8) git.Error!Plan {
    var result: Plan = .{ .arena = .init(allocator) };
    errdefer result.deinit();
    result.branch = try headBranch(result.arena.allocator(), head);
    const config = try git.readOptional(allocator, io, dir, "config", max_config);
    defer if (config) |bytes| allocator.free(bytes);
    try fill(&result, config orelse "");
    return result;
}

fn headBranch(arena: Allocator, head: []const u8) Allocator.Error!?[]const u8 {
    const line = std.mem.trim(u8, head, " \t\r\n");
    const prefix = "ref: refs/heads/";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const name = line[prefix.len..];
    return if (validBranch(name)) try arena.dupe(u8, name) else null;
}

/// Strict remote name: a valid branch-like name with no leading or trailing '/' and no
/// characters git treats specially in refspecs or URLs.
pub fn validRemote(name: []const u8) bool {
    if (!validBranch(name) or name[0] == '/' or name[name.len - 1] == '/') return false;
    for (name) |c| if (std.mem.indexOfScalar(u8, "\"\\:?*", c) != null) return false;
    return true;
}

/// Fills `result` from config text; `result.branch` selects the `[branch]` section to read.
pub fn fill(result: *Plan, text: []const u8) git.Error!void {
    const arena = result.arena.allocator();
    var remotes: std.ArrayList(Plan.Remote) = .empty;
    var fetch_refs: std.ArrayList(Plan.FetchRef) = .empty;
    var includes = false;
    var ambiguous_merge = false;
    var push_default: ?[]const u8 = null;
    var b_remote: ?[]const u8 = null;
    var b_merge: ?[]const u8 = null;
    var b_push: ?[]const u8 = null;
    var parser: Parser = .{ .text = text, .arena = arena };
    while (try parser.next()) |e| {
        if (std.mem.eql(u8, e.section, "include") or std.mem.eql(u8, e.section, "includeif")) includes = true;
        if (std.mem.eql(u8, e.section, "remote")) {
            const sub = e.sub orelse {
                if (std.mem.eql(u8, e.key, "pushdefault")) push_default = e.value;
                continue;
            };
            if (std.mem.eql(u8, e.key, "fetch") and validRemote(sub)) {
                if (fetch_refs.items.len == 128) includes = true else
                    try fetch_refs.append(arena, .{ .remote = sub, .spec = e.value });
            }
            if (!std.mem.eql(u8, e.key, "url") or !validRemote(sub) or remotes.items.len >= max_remotes) continue;
            for (remotes.items) |r| {
                if (std.mem.eql(u8, r.name, sub)) break;
            } else try remotes.append(arena, .{ .name = sub, .url = e.value });
        } else if (std.mem.eql(u8, e.section, "branch")) {
            const branch = result.branch orelse continue;
            if (!std.mem.eql(u8, e.sub orelse continue, branch)) continue;
            if (std.mem.eql(u8, e.key, "remote")) b_remote = e.value;
            if (std.mem.eql(u8, e.key, "merge")) {
                ambiguous_merge = b_merge != null;
                b_merge = e.value;
            }
            if (std.mem.eql(u8, e.key, "pushremote")) b_push = e.value;
        }
    }
    result.remotes = remotes.items;
    result.fetch_refs = fetch_refs.items;
    result.tracking_uncertain = includes or ambiguous_merge;
    if (!result.tracking_uncertain and result.branch != null and (b_remote == null or b_merge == null))
        result.tracking = .unpublished;
    if (b_remote) |remote| if (b_merge) |merge| {
        const prefix = "refs/heads/";
        if (result.find(remote) != null and std.mem.startsWith(u8, merge, prefix) and validBranch(merge[prefix.len..]))
            result.upstream = .{ .remote = remote, .branch = merge[prefix.len..] };
    };
    for ([_]?[]const u8{ b_push, push_default }) |candidate| {
        const name = candidate orelse continue;
        if (result.find(name) != null) {
            result.push_remote = name;
            break;
        }
    }
}

const Entry = struct { section: []const u8, sub: ?[]const u8, key: []const u8, value: []const u8 };

/// Minimal git-config scanner. Section and key names are lowercased; quoted subsections keep case.
const Parser = struct {
    text: []const u8,
    arena: Allocator,
    pos: usize = 0,
    section: []const u8 = "",
    sub: ?[]const u8 = null,

    fn peek(self: *Parser) ?u8 {
        return if (self.pos < self.text.len) self.text[self.pos] else null;
    }

    fn skipLine(self: *Parser) void {
        while (self.peek()) |c| : (self.pos += 1) if (c == '\n') break;
    }

    fn skipBlank(self: *Parser) void {
        while (self.peek()) |c| : (self.pos += 1) if (c != ' ' and c != '\t' and c != '\r') break;
    }

    fn next(self: *Parser) git.Error!?Entry {
        while (true) {
            self.skipBlank();
            const c = self.peek() orelse return null;
            switch (c) {
                '\n' => self.pos += 1,
                '#', ';' => self.skipLine(),
                '[' => try self.header(),
                else => {
                    if (!std.ascii.isAlphabetic(c)) return error.Invalid;
                    return try self.entry();
                },
            }
        }
    }

    fn header(self: *Parser) git.Error!void {
        self.pos += 1;
        const start = self.pos;
        while (self.peek()) |c| : (self.pos += 1) {
            if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.') break;
        }
        const raw = self.text[start..self.pos];
        if (raw.len == 0) return error.Invalid;
        self.sub = null;
        if (std.mem.indexOfScalar(u8, raw, '.')) |dot| {
            self.section = try std.ascii.allocLowerString(self.arena, raw[0..dot]);
            self.sub = try std.ascii.allocLowerString(self.arena, raw[dot + 1 ..]);
        } else self.section = try std.ascii.allocLowerString(self.arena, raw);
        self.skipBlank();
        if (self.peek() == '"') {
            if (self.sub != null) return error.Invalid;
            self.pos += 1;
            var out: std.ArrayList(u8) = .empty;
            while (true) : (self.pos += 1) {
                var c = self.peek() orelse return error.Invalid;
                if (c == '"') break;
                if (c == '\n') return error.Invalid;
                if (c == '\\') {
                    self.pos += 1;
                    c = self.peek() orelse return error.Invalid;
                    if (c == '\n') return error.Invalid;
                }
                if (out.items.len >= max_value) return error.TooLarge;
                try out.append(self.arena, c);
            }
            self.pos += 1;
            self.sub = out.items;
        }
        if (self.peek() != ']') return error.Invalid;
        self.pos += 1;
    }

    fn entry(self: *Parser) git.Error!Entry {
        const start = self.pos;
        while (self.peek()) |c| : (self.pos += 1) if (!std.ascii.isAlphanumeric(c) and c != '-') break;
        const key = try std.ascii.allocLowerString(self.arena, self.text[start..self.pos]);
        self.skipBlank();
        const e: Entry = .{ .section = self.section, .sub = self.sub, .key = key, .value = "true" };
        const c = self.peek() orelse return e;
        if (c == '\n' or c == '#' or c == ';') return e;
        if (c != '=') return error.Invalid;
        self.pos += 1;
        self.skipBlank();
        return .{ .section = e.section, .sub = e.sub, .key = key, .value = try self.value() };
    }

    fn value(self: *Parser) git.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var keep: usize = 0;
        var quoted = false;
        while (self.peek()) |c0| : (self.pos += 1) {
            var c = c0;
            if (c == '\n') break;
            if (c == '\r' and self.pos + 1 < self.text.len and self.text[self.pos + 1] == '\n') continue;
            if (!quoted and (c == '#' or c == ';')) {
                self.skipLine();
                break;
            }
            if (c == '"') {
                quoted = !quoted;
                continue;
            }
            if (c == '\\') {
                self.pos += 1;
                c = self.peek() orelse return error.Invalid;
                if (c == '\r' and self.pos + 1 < self.text.len and self.text[self.pos + 1] == '\n') self.pos += 1;
                if (self.peek() == '\n') continue;
                c = switch (c) {
                    '\\', '"' => c,
                    'n' => '\n',
                    't' => '\t',
                    'b' => 8,
                    else => return error.Invalid,
                };
            }
            if (out.items.len >= max_value) return error.TooLarge;
            try out.append(self.arena, c);
            if (quoted or c0 == '\\' or (c != ' ' and c != '\t')) keep = out.items.len;
        }
        if (quoted) return error.Invalid;
        return out.items[0..keep];
    }
};

test {
    _ = @import("git_remote_config_test.zig");
}
