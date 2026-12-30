//! Opt-in public Git author avatar lookup. Only fixed, public hosts are queried.
const std = @import("std");
const base = @import("zigui_base");
const net = @import("zigui_net");

const Io = std.Io;
const Allocator = std.mem.Allocator;

const max_part_bytes = 100;
const max_json_bytes = 64 * 1024;
const max_image_bytes = 512 * 1024;
const request_timeout_ms = 10_000;

pub const Host = enum { github, codeberg, gitea_com };

/// An owned-in-place remote identity. Every byte is initialized so std.meta.eql is safe.
pub const Repo = struct {
    host: Host = .github,
    owner: [max_part_bytes]u8 = @splat(0),
    owner_len: u8 = 0,
    name: [max_part_bytes]u8 = @splat(0),
    name_len: u8 = 0,

    fn ownerSlice(self: *const Repo) []const u8 {
        return self.owner[0..self.owner_len];
    }

    fn nameSlice(self: *const Repo) []const u8 {
        return self.name[0..self.name_len];
    }
};

pub fn parseRemote(url: []const u8) ?Repo {
    if (url.len == 0 or std.mem.indexOfAny(u8, url, "?#") != null) return null;
    var host: Host = undefined;
    var path: []const u8 = undefined;

    if (std.mem.startsWith(u8, url, "https://")) {
        const authority_start = "https://".len;
        const slash = std.mem.indexOfScalarPos(u8, url, authority_start, '/') orelse return null;
        const authority = url[authority_start..slash];
        host = hostFor(authority) orelse return null;
        path = url[slash + 1 ..];
    } else if (std.mem.startsWith(u8, url, "ssh://git@")) {
        const authority_start = "ssh://git@".len;
        const slash = std.mem.indexOfScalarPos(u8, url, authority_start, '/') orelse return null;
        const authority = url[authority_start..slash];
        host = hostFor(authority) orelse return null;
        path = url[slash + 1 ..];
    } else if (std.mem.startsWith(u8, url, "git@")) {
        const authority_start = "git@".len;
        const colon = std.mem.indexOfScalarPos(u8, url, authority_start, ':') orelse return null;
        if (std.mem.indexOfScalarPos(u8, url, authority_start, '/')) |slash| if (slash < colon) return null;
        host = hostFor(url[authority_start..colon]) orelse return null;
        path = url[colon + 1 ..];
    } else return null;

    var parts = std.mem.splitScalar(u8, path, '/');
    const owner = parts.next() orelse return null;
    var name = parts.next() orelse return null;
    if (parts.next() != null) return null;
    if (std.mem.endsWith(u8, name, ".git")) name = name[0 .. name.len - 4];
    if (!validPart(owner) or !validPart(name) or owner.len > max_part_bytes or name.len > max_part_bytes) return null;

    var repo: Repo = .{ .host = host };
    @memcpy(repo.owner[0..owner.len], owner);
    @memcpy(repo.name[0..name.len], name);
    repo.owner_len = @intCast(owner.len);
    repo.name_len = @intCast(name.len);
    return repo;
}

fn hostFor(host: []const u8) ?Host {
    if (std.mem.eql(u8, host, "github.com")) return .github;
    if (std.mem.eql(u8, host, "codeberg.org")) return .codeberg;
    if (std.mem.eql(u8, host, "gitea.com")) return .gitea_com;
    return null;
}

fn validPart(part: []const u8) bool {
    if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    for (part) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.' => {},
        else => return false,
    };
    return true;
}

pub fn fetch(repo: *const Repo, oid: [20]u8, gpa: Allocator, io: Io, cancel: *const @import("zigui_base").CancelToken) ![]u8 {
    var oid_hex: [40]u8 = undefined;
    for (oid, 0..) |byte, i| _ = std.fmt.bufPrint(oid_hex[i * 2 ..][0..2], "{x:0>2}", .{byte}) catch unreachable;

    var api_url: [512]u8 = undefined;
    const url = switch (repo.host) {
        .github => std.fmt.bufPrint(&api_url, "https://api.github.com/repos/{s}/{s}/commits/{s}?per_page=1", .{ repo.ownerSlice(), repo.nameSlice(), oid_hex[0..] }),
        .codeberg => std.fmt.bufPrint(&api_url, "https://codeberg.org/api/v1/repos/{s}/{s}/git/commits/{s}", .{ repo.ownerSlice(), repo.nameSlice(), oid_hex[0..] }),
        .gitea_com => std.fmt.bufPrint(&api_url, "https://gitea.com/api/v1/repos/{s}/{s}/git/commits/{s}", .{ repo.ownerSlice(), repo.nameSlice(), oid_hex[0..] }),
    } catch return error.InvalidRemote;

    var json_collector = Collector.init(gpa, max_json_bytes);
    defer json_collector.deinit();
    const headers = [_]net.http.Header{.{ .name = "Accept", .value = "application/json" }};
    const status = try net.http.streamDirect(gpa, io, .{
        .url = url,
        .headers = &headers,
        .cancel = cancel,
        .timeout_ms = request_timeout_ms,
    }, json_collector.sink());
    if (status.class() != .success) return error.AvatarUnavailable;

    const parsed = std.json.parseFromSlice(ApiResponse, gpa, json_collector.bytes.items, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    defer parsed.deinit();
    const author = parsed.value.author orelse return error.AvatarUnavailable;
    const avatar = author.avatar_url orelse return error.AvatarUnavailable;
    if (!validImageUrl(repo.host, avatar)) return error.InvalidImageUrl;
    var image_url_buf: [512]u8 = undefined;
    const image_url = if (repo.host == .github)
        try std.fmt.bufPrint(&image_url_buf, "{s}{s}s=128", .{ avatar, if (std.mem.findScalar(u8, avatar, '?') == null) "?" else "&" })
    else
        avatar;

    var image_collector = Collector.init(gpa, max_image_bytes);
    errdefer image_collector.deinit();
    const image_status = try net.http.streamDirect(gpa, io, .{
        .url = image_url,
        .cancel = cancel,
        .timeout_ms = request_timeout_ms,
    }, image_collector.sink());
    if (image_status.class() != .success) return error.AvatarUnavailable;
    if (!validImageBytes(image_collector.bytes.items)) return error.InvalidImage;
    return image_collector.bytes.toOwnedSlice(gpa) catch |err| return err;
}

const ApiResponse = struct {
    author: ?struct { avatar_url: ?[]const u8 = null } = null,
};

const Collector = struct {
    allocator: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    limit: usize,

    fn init(allocator: Allocator, limit: usize) Collector {
        return .{ .allocator = allocator, .limit = limit };
    }

    fn deinit(self: *Collector) void {
        self.bytes.deinit(self.allocator);
    }

    fn sink(self: *Collector) net.http.ChunkSink {
        return .{ .ptr = self, .on_chunk = append };
    }

    fn append(ctx: *anyopaque, chunk: []const u8) net.http.ChunkSink.Action {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        if (chunk.len > self.limit -| self.bytes.items.len) return .stop;
        self.bytes.appendSlice(self.allocator, chunk) catch return .stop;
        return .more;
    }
};

fn validImageUrl(host: Host, url: []const u8) bool {
    const prefix: []const u8 = switch (host) {
        .github => "https://avatars.githubusercontent.com/u/",
        .codeberg => "https://codeberg.org/avatars/",
        .gitea_com => "https://gitea.com/avatars/",
    };
    if (!std.mem.startsWith(u8, url, prefix)) return false;
    const suffix = url[prefix.len..];
    if (suffix.len == 0 or suffix.len > 256) return false;
    if (host == .github) {
        var end = suffix.len;
        if (std.mem.indexOfScalar(u8, suffix, '?')) |q| {
            if (!std.mem.startsWith(u8, suffix[q..], "?v=") or suffix.len == q + 3) return false;
            for (suffix[q + 3 ..]) |c| if (c < '0' or c > '9') return false;
            end = q;
        }
        if (end == 0) return false;
        for (suffix[0..end]) |c| if (c < '0' or c > '9') return false;
        return true;
    }
    var segments = std.mem.splitScalar(u8, suffix, '/');
    while (segments.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return false;
        for (segment) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.' => {},
            else => return false,
        };
    }
    return true;
}

fn validImageBytes(bytes: []const u8) bool {
    return (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) or
        (bytes.len >= 3 and std.mem.eql(u8, bytes[0..3], "\xff\xd8\xff"));
}

test "Git avatar propagates cancellation before requesting commit metadata" {
    const repo = parseRemote("https://github.com/octo/demo.git").?;
    var token: base.CancelToken = .{};
    token.cancel();
    try std.testing.expectError(error.Canceled, fetch(
        &repo,
        @splat(0),
        std.testing.allocator,
        std.testing.io,
        &token,
    ));
}

test "Git avatar parses supported remotes" {
    const expected = parseRemote("https://github.com/octo/demo.git").?;
    try std.testing.expectEqual(Host.github, expected.host);
    try std.testing.expectEqualStrings("octo", expected.ownerSlice());
    try std.testing.expectEqualStrings("demo", expected.nameSlice());
    try std.testing.expect(std.meta.eql(expected, parseRemote("ssh://git@github.com/octo/demo.git").?));
    try std.testing.expect(std.meta.eql(expected, parseRemote("git@github.com:octo/demo").?));
    try std.testing.expect(parseRemote("git@github.com/a:demo") == null);
    try std.testing.expect(parseRemote("https://codeberg.org/a/b") != null);
    try std.testing.expect(parseRemote("https://gitea.com/a/b") != null);
}

test "Git avatar rejects unsafe remotes" {
    for ([_][]const u8{
        "http://github.com/a/b",    "https://github.com/a/b?x=1",  "https://github.com/a/b/c",
        "https://github.com/a/%62", "ssh://git@github.com:22/a/b", "git@github.com/a/b",
        "https://evil.example/a/b", "https://github.com/a/../b",
    }) |url| try std.testing.expect(parseRemote(url) == null);
}

test "Git avatar validates fixed image hosts" {
    try std.testing.expect(validImageUrl(.github, "https://avatars.githubusercontent.com/u/123?v=4"));
    try std.testing.expect(validImageUrl(.codeberg, "https://codeberg.org/avatars/abcdef"));
    try std.testing.expect(validImageUrl(.gitea_com, "https://gitea.com/avatars/abcdef"));
    try std.testing.expect(!validImageUrl(.github, "https://avatars.githubusercontent.com/u/123?x=http://127.0.0.1"));
    try std.testing.expect(!validImageUrl(.github, "https://avatars.githubusercontent.com/u/123/../../secret"));
    try std.testing.expect(!validImageUrl(.codeberg, "https://evil.example/avatars/abcdef"));
    try std.testing.expect(!validImageUrl(.codeberg, "https://codeberg.org/avatars/a/../b"));
    try std.testing.expect(!validImageUrl(.gitea_com, "https://gitea.com/avatars/./a"));
}
