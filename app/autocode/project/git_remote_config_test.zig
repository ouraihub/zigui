const std = @import("std");
const config = @import("git_remote_config.zig");
const project = @import("root.zig");
const t = std.testing;
const io = t.io;
const a = t.allocator;
const Dir = std.Io.Dir;

const text =
    \\[core]
    \\    bare = false
    \\[remote "origin"]
    \\    url = "https://example.test/a.git" # inline comment
    \\    fetch = +refs/heads/*:refs/remotes/origin/*
    \\[remote "-bad"]
    \\    url = x
    \\[remote "bad/"]
    \\    url = y
    \\[Remote "Fork"]
    \\    URL = C:\\repos\\fork ; comment
    \\[remote "origin"]
    \\    url = ignored-duplicate
    \\[remote]
    \\    pushDefault = origin
    \\[include]
    \\    path = other.config
    \\[branch.main]
    \\    remote = origin
    \\    merge = refs/heads/tr\
    \\unk
    \\    pushRemote = "Fork"
    \\[branch "dev"]
    \\    remote = "with \"quote\" \\ x\t;y" ; c
    \\
;

fn modelFor(dir: Dir) !project.Model {
    var path: [Dir.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(io, &path);
    return project.Model.init(a, io, path[0..len], .{});
}

test "Git remote plan reads remotes, upstream, and push remote" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var model = try modelFor(tmp.dir);
    defer model.deinit();
    try t.expectError(error.NotRepository, config.plan(&model, a));
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/config", .data = text });
    {
        var p = try config.plan(&model, a);
        defer p.deinit();
        try t.expectEqualStrings("main", p.branch.?);
        try t.expectEqual(2, p.remotes.len);
        try t.expectEqualStrings("origin", p.remotes[0].name);
        try t.expectEqualStrings("https://example.test/a.git", p.remotes[0].url);
        try t.expectEqualStrings("Fork", p.remotes[1].name);
        try t.expectEqualStrings("C:\\repos\\fork", p.remotes[1].url);
        try t.expectEqualStrings("origin", p.upstream.?.remote);
        try t.expectEqualStrings("trunk", p.upstream.?.branch);
        try t.expectEqualStrings("Fork", p.push_remote.?);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "0123456789012345678901234567890123456789\n" });
    {
        var p = try config.plan(&model, a);
        defer p.deinit();
        try t.expect(p.branch == null);
        try t.expect(p.upstream == null);
        try t.expectEqual(2, p.remotes.len);
        try t.expectEqualStrings("origin", p.push_remote.?);
    }
}

test "Git config values decode quotes and escapes" {
    var p: config.Plan = .{ .arena = .init(a) };
    defer p.deinit();
    p.branch = "dev";
    try config.fill(&p, "[remote \"up\\\"x\"]\nurl = 1\n[remote \"r\"]\nurl = \"a;b\" \\\" \\t\\n#c\n[branch \"dev\"]\nremote = .\nmerge = refs/heads/dev\n");
    try t.expectEqual(1, p.remotes.len);
    try t.expectEqualStrings("a;b \" \t\n", p.remotes[0].url);
    try t.expect(p.upstream == null);
}
