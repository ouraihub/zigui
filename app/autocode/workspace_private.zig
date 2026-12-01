//! Shared private-path policy for local workspace tools.
const std = @import("std");
const builtin = @import("builtin");
const settings = @import("autocode_settings_contract");
const files = @import("autocode_project").editor_file;
const recovery = @import("workspace_recovery.zig");

pub fn private(general: settings.General, path: []const u8) bool {
    // Fail closed for unsupported names, paths with alternate separators, and
    // Windows short-name aliases. These are never persisted as drafts either.
    if (!files.validRelative(path) or (builtin.os.tag == .windows and std.mem.indexOfScalar(u8, path, '~') != null)) return true;
    for (general.private_files) |pattern| if (matches(pattern, path)) return true;
    return false;
}

fn sep(ch: u8) bool {
    return ch == '/' or ch == '\\';
}

fn scalar(str: []const u8) usize {
    return @min(str.len, std.unicode.utf8ByteSequenceLength(str[0]) catch 1);
}

/// `*`/`?` match within a component, and `**` as a component crosses
/// directories (including zero). A bare name pattern also matches a basename.
/// Matching is case-insensitive on Windows, including UTF-8 path names.
fn matches(pattern: []const u8, path: []const u8) bool {
    if (pattern.len == 0 or !std.unicode.utf8ValidateSlice(pattern)) return false;
    if (std.mem.indexOfAny(u8, pattern, "/\\") == null) {
        const name = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
        return matchComponent(pattern, name);
    }
    // Each later globstar supersedes the preceding one for retry: it can
    // absorb any remaining components without revisiting earlier matches.
    var p: usize = 0;
    var s: usize = 0;
    var retry_pattern: ?usize = null;
    var retry_path: usize = 0;
    while (true) {
        if (p == pattern.len and s == path.len) return true;
        if (p < pattern.len) {
            var end = p;
            while (end < pattern.len and !sep(pattern[end])) : (end += 1) {}
            const next_p = @min(end + 1, pattern.len);
            if (std.mem.eql(u8, pattern[p..end], "**")) {
                if (next_p == pattern.len) return true;
                retry_pattern = next_p;
                retry_path = s;
                p = next_p;
                continue;
            }
            if (s < path.len) {
                const stop = std.mem.indexOfScalarPos(u8, path, s, '/') orelse path.len;
                if (matchComponent(pattern[p..end], path[s..stop])) {
                    p = next_p;
                    s = @min(stop + 1, path.len);
                    continue;
                }
            }
        }
        p = retry_pattern orelse return false;
        if (retry_path == path.len) return false;
        const stop = std.mem.indexOfScalarPos(u8, path, retry_path, '/') orelse path.len;
        retry_path = @min(stop + 1, path.len);
        s = retry_path;
    }
}

fn matchComponent(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var s: usize = 0;
    var retry_pattern: ?usize = null;
    var retry_name: usize = 0;
    while (s < name.len) {
        if (p < pattern.len) switch (pattern[p]) {
            '*' => {
                p += 1;
                retry_pattern = p;
                retry_name = s;
                continue;
            },
            else => {
                const p_len = scalar(pattern[p..]);
                const s_len = scalar(name[s..]);
                if (pattern[p] == '?' or recovery.samePath(pattern[p..][0..p_len], name[s..][0..s_len])) {
                    p += p_len;
                    s += s_len;
                    continue;
                }
            },
        };
        p = retry_pattern orelse return false;
        retry_name += scalar(name[retry_name..]);
        s = retry_name;
    }
    while (p < pattern.len and pattern[p] == '*') : (p += 1) {}
    return p == pattern.len;
}

test "private globs match zero or more directories and Unicode scalars" {
    const t = std.testing;
    try t.expect(matches("**/.env*", ".env"));
    try t.expect(matches("**/*.pem", "one/two/key.pem"));
    try t.expect(matches("secrets\\**\\?.txt", "secrets/a/😀.txt"));
    try t.expect(matches("*.pem", "one/two/key.pem"));
    try t.expect(!matches("one/*.pem", "one/two/key.pem"));
    try t.expect(!matches("**/public/*.txt", "one/private/info.txt"));
    try t.expect(private(.{}, "dir/secrets.yml"));
    try t.expect(!private(.{}, "dir/public.txt"));
}
