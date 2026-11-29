//! Prove ownership of an executable without running it or its shim.
const std = @import("std");
const identity = @import("spec.zig");
const paths = @import("global_paths.zig");
const destination = @import("global_destination.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const path = std.fs.path;
const mem = std.mem;
const Runner = identity.Runner;
const Spec = identity.Spec;
const Sha256 = std.crypto.hash.sha2.Sha256;
pub const Digest = [Sha256.digest_length]u8;
const Manager = destination.Manager;
const Destination = destination.Destination;
const exists = paths.exists;
const equalPath = paths.equalPath;
const inside = paths.inside;
const canonicalFile = paths.canonicalFile;
const sameName = paths.sameName;
const isJs = paths.isJs;
const text_limit = 256 * 1024;

pub fn prove(a: Allocator, io: Io, spec: Spec, exe: []const u8, cwd: []const u8, manager: Manager, tool: Runner, dest: Destination) !?Digest {
    const pkg = try path.join(a, &.{ dest.root, spec.package });
    defer a.free(pkg);
    if (!try exists(io, pkg)) return null;
    const root = try identity.canonical(a, io, dest.root);
    defer a.free(root);
    if (!equalPath(root, dest.root)) return null;
    const real_pkg = try identity.canonical(a, io, pkg);
    defer a.free(real_pkg);
    if (!inside(real_pkg, root)) return null;
    var dir = try Dir.openDirAbsolute(io, real_pkg, .{});
    defer dir.close(io);
    const manifest = try readText(a, io, dir, "package.json");
    defer a.free(manifest);
    // Match the fixed package/bin, independent of the version installed by the user.
    const relative = try identity.binPath(a, manifest, spec, null);
    defer a.free(relative);
    normalizeSeparators(relative);
    const entry_path = try path.join(a, &.{ real_pkg, relative });
    defer a.free(entry_path);
    const entry = try canonicalFile(a, io, entry_path);
    defer a.free(entry);
    if (!inside(entry, real_pkg)) return null;

    const resolved = try canonicalFile(a, io, exe);
    defer a.free(resolved);
    const wanted_bin = try identity.canonical(a, io, dest.bin);
    defer a.free(wanted_bin);
    if (!equalPath(wanted_bin, dest.bin)) return null;
    const parent = try identity.canonical(a, io, path.dirname(exe) orelse return null);
    defer a.free(parent);
    const in_bin = equalPath(parent, wanted_bin);
    const companion_path = try companionPath(a, exe);
    defer a.free(companion_path);
    const has_companion = try exists(io, companion_path);
    const file_name = path.basename(exe);
    const extension = path.extension(exe);
    const named_bin = sameName(file_name[0 .. file_name.len - extension.len], spec.bin);
    var companion_digest: ?Digest = null;
    const exe_digest: Digest = if (has_companion) blk: {
        if (manager != .bun or !in_bin or !named_bin or !sameName(extension, ".exe")) return null;
        // The companion belongs to this bin's launcher, not to a symlinked executable elsewhere.
        if (!equalPath(path.dirname(resolved) orelse return null, wanted_bin) or !sameName(path.basename(resolved), file_name)) return null;
        const bytes = try readText(a, io, Dir.cwd(), companion_path);
        defer a.free(bytes);
        if (!try bunReferences(a, io, bytes, parent, entry)) return null;
        companion_digest = hash(bytes);
        break :blk try digestFile(io, resolved);
    } else if (equalPath(resolved, entry)) blk: {
        const actual_name = path.basename(entry);
        const literal_entry = equalPath(parent, path.dirname(entry) orelse return null) and sameName(file_name, actual_name);
        if (!(literal_entry and isJs(entry)) and !(in_bin and named_bin and extension.len == 0)) return null;
        break :blk try digestFile(io, resolved);
    } else blk: {
        if (!in_bin or !named_bin) return null;
        const cmd = sameName(extension, ".cmd") or sameName(extension, ".bat");
        if (!cmd and extension.len != 0) return null;
        if (!equalPath(path.dirname(resolved) orelse return null, wanted_bin) or !sameName(path.basename(resolved), file_name)) return null;
        const bytes = try readText(a, io, Dir.cwd(), exe);
        defer a.free(bytes);
        if (!try shimReferences(a, io, bytes, cmd, parent, entry)) return null;
        break :blk hash(bytes);
    };

    const entry_digest = if (equalPath(resolved, entry)) exe_digest else try digestFile(io, entry);
    var fingerprint = Sha256.init(.{});
    for ([_][]const u8{ @tagName(manager), spec.id, spec.package, spec.version, spec.bin, exe, resolved, dest.root, dest.bin, dest.prefix, real_pkg, entry, tool.exe, tool.prefix orelse "", cwd }) |field| {
        fingerprint.update(field);
        fingerprint.update("\x00");
    }
    fingerprint.update(&hash(manifest));
    fingerprint.update(&entry_digest);
    fingerprint.update(&exe_digest);
    if (companion_digest) |digest| fingerprint.update(&digest);
    fingerprint.update(&try digestFile(io, tool.exe));
    if (tool.prefix) |script| fingerprint.update(&try digestFile(io, script));
    return fingerprint.finalResult();
}

fn normalizeSeparators(p: []u8) void {
    for (p) |*c| if (c.* == '/' or c.* == '\\') {
        c.* = path.sep;
    };
}

fn hash(bytes: []const u8) Digest {
    var digest: Digest = undefined;
    Sha256.hash(bytes, &digest, .{});
    return digest;
}

fn openRegular(io: Io, dir: Dir, file: []const u8) !Io.File {
    const options: Dir.StatFileOptions = .{ .follow_symlinks = false };
    if ((try dir.statFile(io, file, options)).kind != .file) return error.UnverifiedInstallation;
    const handle = try dir.openFile(io, file, .{ .follow_symlinks = false });
    errdefer handle.close(io);
    if ((try handle.stat(io)).kind != .file) return error.UnverifiedInstallation;
    return handle;
}

fn readText(a: Allocator, io: Io, dir: Dir, file: []const u8) ![]u8 {
    const handle = try openRegular(io, dir, file);
    defer handle.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = handle.reader(io, &buffer);
    return reader.interface.allocRemaining(a, .limited(text_limit));
}

fn digestFile(io: Io, file: []const u8) !Digest {
    const handle = try openRegular(io, Dir.cwd(), file);
    defer handle.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = handle.reader(io, &buffer);
    var digest = Sha256.init(.{});
    while (true) {
        const bytes = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        digest.update(bytes);
        reader.interface.toss(bytes.len);
    }
    return digest.finalResult();
}

pub fn companionPath(a: Allocator, exe: []const u8) ![]const u8 {
    return mem.concat(a, u8, &.{ exe[0 .. exe.len - path.extension(exe).len], ".bunx" });
}

fn resolveRelative(a: Allocator, io: Io, base: []const u8, relative: []const u8) !?[]const u8 {
    if (relative.len == 0 or relative[0] == '/' or relative[0] == '\\' or mem.findAny(u8, relative, ":\x00\r\n") != null) return null;
    const normalized = try a.dupe(u8, relative);
    defer a.free(normalized);
    normalizeSeparators(normalized);
    const joined = try path.join(a, &.{ base, normalized });
    defer a.free(joined);
    const resolved = canonicalFile(a, io, joined) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    return resolved;
}

fn bunReferences(a: Allocator, io: Io, bytes: []const u8, parent: []const u8, entry: []const u8) !bool {
    if (bytes.len % 2 != 0) return false;
    const units = try a.alloc(u16, bytes.len / 2);
    defer a.free(units);
    for (units, 0..) |*unit, i| unit.* = mem.readInt(u16, bytes[i * 2 ..][0..2], .little);
    const end = mem.findScalar(u16, units, 0) orelse return false;
    for (units[0..end]) |*unit| unit.* = mem.nativeToLittle(u16, unit.*);
    const relative = try std.unicode.utf16LeToUtf8Alloc(a, units[0..end]);
    defer a.free(relative);
    const target = mem.trim(u8, relative, "\"");
    var matched = false;
    for ([_]?[]const u8{ parent, path.dirname(parent) }) |base| {
        const found = try resolveRelative(a, io, base orelse continue, target) orelse continue;
        defer a.free(found);
        if (!equalPath(found, entry)) return false;
        matched = true;
    }
    return matched;
}

fn nodeInvocation(line: []const u8, cmd: bool) ?[]const u8 {
    // cmd-shim's generated Windows invocation, or a simple node invocation.
    const cmd_prefixes = [_][]const u8{ "endLocal & goto #_undefined_# 2>NUL || title %COMSPEC% & \"%_prog%\"", "\"%_prog%\"", "\"%~dp0\\node.exe\"", "\"%dp0%\\node.exe\"", "node.exe", "node" };
    const sh_prefixes = [_][]const u8{ "exec \"$basedir/node\"", "exec \"${basedir}/node\"", "exec \"$basedir/node.exe\"", "exec node", "exec node.exe" };
    const candidate = if (cmd) mem.trimStart(u8, line, "@") else line;
    const prefixes: []const []const u8 = if (cmd) &cmd_prefixes else &sh_prefixes;
    for (prefixes) |prefix| {
        if (candidate.len <= prefix.len or !(candidate[prefix.len] == ' ' or candidate[prefix.len] == '\t')) continue;
        if (if (cmd) !std.ascii.eqlIgnoreCase(candidate[0..prefix.len], prefix) else !mem.eql(u8, candidate[0..prefix.len], prefix)) continue;
        return mem.trimStart(u8, candidate[prefix.len..], " \t");
    }
    return null;
}

pub fn shimReferences(a: Allocator, io: Io, bytes: []const u8, cmd: bool, parent: []const u8, entry: []const u8) !bool {
    if (!std.unicode.utf8ValidateSlice(bytes) or mem.findScalar(u8, bytes, 0) != null) return false;
    var lines = mem.splitScalar(u8, bytes, '\n');
    if (!cmd) {
        const shebang = mem.trimEnd(u8, lines.next() orelse return false, "\r");
        if (!mem.eql(u8, shebang, "#!/bin/sh") and !mem.eql(u8, shebang, "#!/usr/bin/env sh")) return false;
    }
    var matched = false;
    while (lines.next()) |raw| {
        const line = mem.trim(u8, raw, " \t\r");
        var args = nodeInvocation(line, cmd) orelse {
            if (!shimScaffolding(line, cmd)) return false;
            continue;
        };
        if (mem.cutPrefix(u8, args, "--preserve-symlinks ")) |remaining| args = mem.trimStart(u8, remaining, " \t");
        const quoted = mem.cutPrefix(u8, args, "\"") orelse return false;
        const end = mem.findScalar(u8, quoted, '"') orelse return false;
        if (!mem.eql(u8, mem.trimStart(u8, quoted[end + 1 ..], " \t"), if (cmd) "%*" else "\"$@\"")) return false;
        const token = quoted[0..end];
        const markers: []const []const u8 = if (cmd) &.{ "%dp0%", "%~dp0", "%basedir%" } else &.{ "$basedir", "${basedir}", "$basedir_win" };
        for (markers) |marker| {
            const suffix = if (cmd) blk: {
                if (!std.ascii.startsWithIgnoreCase(token, marker)) continue;
                break :blk token[marker.len..];
            } else mem.cutPrefix(u8, token, marker) orelse continue;
            if (suffix.len == 0 or (suffix[0] != '/' and suffix[0] != '\\')) continue;
            const relative = mem.trimStart(u8, suffix, "/\\");
            if (mem.findAny(u8, relative, if (cmd) "%!" else "$`") != null) return false;
            const target = try resolveRelative(a, io, parent, relative) orelse return false;
            defer a.free(target);
            if (!equalPath(target, entry)) return false;
            matched = true;
            break;
        } else return false;
    }
    return matched;
}

// Ignore only comments and recognized npm/pnpm boilerplate, not arbitrary commands
// next to an otherwise matching invocation.
fn shimScaffolding(line: []const u8, cmd: bool) bool {
    if (line.len == 0) return true;
    if (cmd) {
        const text = mem.trimStart(u8, line, "@");
        if (mem.findAny(u8, text, "\r\n") != null or mem.endsWith(u8, text, "^")) return false;
        if ((mem.startsWith(u8, text, "::") or std.ascii.startsWithIgnoreCase(text, "rem ")) and mem.findAny(u8, text, "&|<>") == null) return true;
        for ([_][]const u8{
            "echo off",                       "goto start",                     ":find_dp0",                     "set dp0=%~dp0",      "exit /b",                       ":start",   "setlocal", "call :find_dp0",
            "if exist \"%dp0%\\node.exe\" (", "if exist \"%~dp0\\node.exe\" (", "set \"_prog=%dp0%\\node.exe\"", "set \"_prog=node\"", "set pathext=%PATHEXT:;.JS;=;%", ") else (", ")",        "if not defined node_path (",
        }) |known| if (std.ascii.eqlIgnoreCase(text, known)) return true;
        return std.ascii.startsWithIgnoreCase(text, "set \"node_path=") and
            mem.endsWith(u8, text, "\"") and mem.count(u8, text, "\"") == 2;
    }
    if (line[0] == '#') return true;
    for ([_][]const u8{
        "basedir=`dirname \"$0\"`",                                   "basedir=$(dirname \"$(echo \"$0\" | sed -e 's,\\\\,/,g')\")", "case `uname` in",
        "*CYGWIN*|*MINGW*|*MSYS*)",                                   "if command -v cygpath > /dev/null 2>&1; then",                "basedir=`cygpath -w \"$basedir\"`",
        "if [ -x \"$basedir/node\" ]; then",                          "if [ -x \"$basedir/node.exe\" ]; then",                       "fi",
        "esac",                                                       ";;",                                                          "else",
        // pnpm's Windows runtime and symlink-resolution branches.
        "link=\"$0\"",                                                "case \"$link\" in",                                           "*/*|*\\\\*) ;;",
        "*) link=\"./$link\" ;;",                                     "hops=0",                                                      "while [ -L \"$link\" ] && [ \"$hops\" -lt 40 ]; do",
        "hops=$((hops+1))",                                           "target=$(command -p readlink \"$link\")",                     "case \"$target\" in",
        "/*) link=\"$target\" ;;",                                    "*)  link=\"${link%/*}/$target\" ;;",                          "done",
        "basedir=$(echo \"$link\" | command -p sed -e 's,\\\\,/,g')", "basedir=\"${basedir%/*}\"",                                   "basedir_win=\"$basedir\"",
        "exe=\"\"",                                                   "msys=\"\"",                                                   "case `command -p uname -a` in",
        "basedir_win=`cygpath -w \"$basedir\"`",                      "exe=\".exe\"",                                                "msys=\"true\"",
        "*WSL2*)",                                                    "if command -v wslpath > /dev/null 2>&1; then",                "basedir_win=\"$(wslpath -w \"$basedir\" 2> /dev/null)\"",
        "if [ $? -ne 0 ] || [ -z \"$basedir_win\" ]; then",           "if [ -z \"$NODE_PATH\" ]; then",                              "if [ -n \"$exe\" ] && [ -x \"$basedir/node.exe\" ]; then",
        "elif [ -x \"$basedir/node\" ]; then",                        "elif command -v node >/dev/null 2>&1; then",                  "elif [ -n \"$exe\" ] && command -v node.exe >/dev/null 2>&1; then",
    }) |known| if (mem.eql(u8, line, known)) return true;
    return mem.startsWith(u8, line, "export NODE_PATH=\"") and mem.endsWith(u8, line, "\"") and
        mem.count(u8, line, "\"") == 2 and mem.findScalar(u8, line, '`') == null and mem.indexOf(u8, line, "$(") == null;
}
