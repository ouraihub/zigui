//! Per-line search using only the checked project's scan and preview reads.
const std = @import("std");
const project = @import("root.zig");
const contract = @import("autocode_project_contract");
const matcher = @import("autocode_syntax").search;
const SearchResult = contract.SearchResult;

const max_context_lines = 32;
const max_context_bytes = 4096;
pub const SearchOptions = struct {
    /// Number of lines on each side of a match to include in `Hit.context`.
    context_lines: usize = 0,
    match: matcher.Options = .{},
    include_ignored: bool = false,
};

const max_excerpt = 320;
const max_hits = 200;
const max_files = 2048;
const max_file_bytes = 256 * 1024;
const max_total_bytes = 16 * 1024 * 1024;
const Cancel = ?*const std.atomic.Value(bool);

test {
    _ = @import("search/dataflow.zig");
}

pub fn validateQuery(query: []const u8) project.Error!void {
    if (query.len > contract.max_search_query) return error.TooLarge;
    if (!std.unicode.utf8ValidateSlice(query) or std.mem.indexOfScalar(u8, query, 0) != null)
        return error.InvalidUtf8;
}

pub fn find(model: *project.Model, query: []const u8, cancel: Cancel) project.Error!SearchResult {
    return findWithOptions(model, query, cancel, .{});
}

pub fn findWithOptions(
    model: *project.Model,
    query: []const u8,
    cancel: Cancel,
    options: SearchOptions,
) project.Error!SearchResult {
    return run(.serial, model, query, cancel, options, null);
}

pub const RunStats = struct { peak_input_bytes: usize = 0 };

/// Parallel is an explicit experiment, never selected by the workspace worker.
pub fn run(comptime mode: enum { serial, parallel }, model: *project.Model, query: []const u8, cancel: Cancel, options: SearchOptions, stats: ?*RunStats) project.Error!SearchResult {
    if (mode == .parallel and options.match.regex) return findWithOptions(model, query, cancel, options);
    try validateQuery(query);
    try checkCanceled(cancel);
    var result: SearchResult = .{ .arena = .init(model.allocator) };
    errdefer result.deinit();
    if (query.len == 0) return result;
    const compiled = matcher.Matcher.init(query, options.match, cancel) catch |err| return matchError(err);
    defer compiled.deinit();

    const scan_options: project.ScanOptions = .{
        .max_visited_entries = 40_000,
        .max_path_bytes = 8 * 1024 * 1024,
        .complete = true,
        .cancel = cancel,
    };
    var snapshot = model.scan(scan_options) catch |err| switch (err) {
        // The scan does not return a partial tree. Don't pick an arbitrary filesystem-order subset.
        error.EntryLimitExceeded => {
            try checkCanceled(cancel);
            result.limited = true;
            return result;
        },
        else => return err,
    };
    defer snapshot.deinit();
    result.limited = snapshot.limited;

    var collector = Collector{ .result = &result, .context_lines = @min(options.context_lines, max_context_lines), .cancel = cancel, .compiled = compiled };
    const Pipeline = if (mode == .parallel) @import("search/dataflow.zig").Pipeline else void;
    var pipeline: Pipeline = undefined;
    if (mode == .parallel) try pipeline.init(model, query, options.match, &collector, stats);
    defer if (mode == .parallel) pipeline.deinit();
    var files_left: usize = max_files;
    var bytes_left: usize = max_total_bytes;
    for (snapshot.items()) |entry| {
        try checkCanceled(cancel);
        if (entry.ignored and !options.include_ignored) continue;
        if (entry.kind == .directory) {
            if (entry.lazy or entry.depth == scan_options.max_depth) result.limited = true;
            continue;
        }
        if (files_left == 0 or bytes_left == 0) {
            result.limited = true;
            break;
        }
        if (mode == .parallel and try pipeline.makeRoom()) break;
        files_left -= 1;
        const budget = @min(bytes_left, max_file_bytes);
        const bytes = model.readPreview(entry.relative_path, budget) catch |err| {
            if (err == error.OutOfMemory) return err;
            bytes_left -= budget;
            if (err != error.InvalidUtf8) result.limited = true;
            continue;
        };
        bytes_left -= bytes.len;
        if (mode == .parallel) {
            try pipeline.submit(entry.relative_path, bytes);
        } else {
            defer model.allocator.free(bytes);
            if (stats) |s| s.peak_input_bytes = @max(s.peak_input_bytes, bytes.len);
            var matches: Matches = .{};
            try matches.scan(bytes, compiled, collector.remaining, max_hits - collector.count);
            if (try collector.merge(entry.relative_path, bytes, &matches)) break;
        }
    }
    if (mode == .parallel) try pipeline.finish();
    try checkCanceled(cancel);
    result.hits = try result.arena.allocator().dupe(SearchResult.Hit, collector.hits[0..collector.count]);
    return result;
}

const work_budget = 16_000_000;
fn withoutBom(bytes: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes;
}

/// Match offsets borrow the owner's checked file. No arena or Model crosses threads.
pub const Matches = struct {
    const Line = struct { start: usize, len: usize, number: usize, offset: usize };
    lines: [max_hits]Line = undefined,
    count: usize = 0,
    limited: bool = false,
    truncated: bool = false,
    spent: usize = 0,

    fn scan(self: *Matches, bytes: []const u8, compiled: matcher.Matcher, budget: usize, limit: usize) project.Error!void {
        var remaining = budget;
        defer self.spent = budget - remaining;
        var lines = std.mem.splitScalar(u8, withoutBom(bytes), '\n');
        var line_no: usize = 0;
        var start: usize = 0;
        while (lines.next()) |raw| : ({
            line_no += 1;
            start += raw.len + 1;
        }) {
            const line = std.mem.trimEnd(u8, raw, "\r");
            const offset = (compiled.findBounded(line, 0, &remaining) catch |err| switch (err) {
                error.RegexLimit => {
                    self.limited = true;
                    if (remaining == 0) break;
                    continue;
                },
                else => return matchError(err),
            } orelse continue).start;
            if (self.count == limit) {
                self.truncated = true;
                break;
            }
            self.lines[self.count] = .{ .start = start, .len = line.len, .number = line_no, .offset = offset };
            self.count += 1;
        }
    }

    pub fn scanLiteral(self: *Matches, bytes: []const u8, compiled: matcher.Matcher) project.Error!void {
        try self.scan(bytes, compiled, work_budget, max_hits);
    }
};

pub const Collector = struct {
    result: *SearchResult,
    compiled: matcher.Matcher,
    cancel: Cancel,
    context_lines: usize,
    hits: [max_hits]SearchResult.Hit = undefined,
    count: usize = 0,
    remaining: usize = work_budget,

    pub fn merge(self: *Collector, path: []const u8, bytes: []const u8, matches: *Matches) project.Error!bool {
        try checkCanceled(self.cancel);
        // A speculative job cannot spend the work reserved by earlier files.
        if (matches.spent > self.remaining) {
            matches.* = .{};
            try matches.scan(bytes, self.compiled, self.remaining, max_hits - self.count);
        }
        self.remaining -= matches.spent;
        const take = @min(matches.count, max_hits - self.count);
        const stop = matches.truncated or take < matches.count or self.remaining == 0;
        self.result.limited = self.result.limited or matches.limited or stop;
        if (take == 0) return stop;
        const a = self.result.arena.allocator();
        const owned_path = try a.dupe(u8, path);
        const content = withoutBom(bytes);
        for (matches.lines[0..take]) |hit| {
            const line = content[hit.start..][0..hit.len];
            const context = try contextWindow(a, content, hit.start, self.context_lines);
            self.hits[self.count] = .{
                .path = owned_path,
                .line = hit.number,
                .column = std.unicode.utf8CountCodepoints(line[0..hit.offset]) catch unreachable,
                .excerpt = try a.dupe(u8, excerpt(line, hit.offset)),
                .context = context.text,
                .context_before = context.before,
            };
            self.count += 1;
        }
        return stop;
    }
};

test "workspace search charges earlier files before publishing speculative matches" {
    const t = std.testing;
    const compiled = try matcher.Matcher.init("needle", .{}, null);
    defer compiled.deinit();
    var result: SearchResult = .{ .arena = .init(t.allocator) };
    defer result.deinit();
    var collector = Collector{ .result = &result, .compiled = compiled, .cancel = null, .context_lines = 0 };
    var first: Matches = .{};
    var second: Matches = .{};
    try first.scanLiteral("needle", compiled);
    try second.scanLiteral("needle\nneedle", compiled);
    collector.remaining = first.spent + 1;
    try t.expect(!try collector.merge("a", "needle", &first));
    try t.expect(try collector.merge("b", "needle\nneedle", &second));
    try t.expect(result.limited);
    try t.expectEqual(1, collector.count);
    try t.expectEqualStrings("a", collector.hits[0].path);
}

fn checkCanceled(cancel: Cancel) project.Error!void {
    if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
}

fn matchError(err: matcher.Error) project.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidRegex => error.InvalidRegex,
        error.InvalidUtf8 => error.InvalidUtf8,
        error.RegexLimit, error.TooLarge => error.TooLarge,
        error.Canceled => error.Canceled,
        else => error.ReadFailed,
    };
}

fn excerpt(line: []const u8, offset: usize) []const u8 {
    if (line.len <= max_excerpt) return line;
    var start = @min(offset -| ((max_excerpt - contract.max_search_query) / 2), line.len - max_excerpt);
    while (line[start] & 0xc0 == 0x80) start += 1;
    var end = @min(start + max_excerpt, line.len);
    while (end < line.len and line[end] & 0xc0 == 0x80) end -= 1;
    return line[start..end];
}

fn contextWindow(allocator: std.mem.Allocator, content: []const u8, line_start: usize, context_lines: usize) !struct { text: []const u8, before: usize } {
    if (context_lines == 0) return .{ .text = "", .before = 0 };
    var start = line_start;
    var before: usize = 0;
    while (before < context_lines and start != 0) : (before += 1) {
        const newline = std.mem.lastIndexOfScalar(u8, content[0 .. start - 1], '\n') orelse {
            start = 0;
            break;
        };
        start = newline + 1;
    }
    var end = line_start;
    while (end < content.len and content[end] != '\n') end += 1;
    var after: usize = 0;
    while (after < context_lines and end < content.len) : (after += 1) {
        end += 1;
        while (end < content.len and content[end] != '\n') end += 1;
    }
    if (end - start > max_context_bytes) {
        start = line_start -| (max_context_bytes / 2);
        end = @min(content.len, start + max_context_bytes);
        if (end - start < max_context_bytes) start = end - max_context_bytes;
        while (start < end and (content[start] & 0xc0) == 0x80) start += 1;
        while (end > start and end < content.len and (content[end] & 0xc0) == 0x80) end -= 1;
    }
    return .{ .text = try allocator.dupe(u8, content[start..end]), .before = std.mem.count(u8, content[start..line_start], "\n") };
}

fn modelIn(tmp: std.testing.TmpDir, options: project.Model.InitOptions) !project.Model {
    try tmp.dir.createDirPath(std.testing.io, ".git");
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path);
    return project.Model.init(std.testing.allocator, std.testing.io, path[0..len], options);
}

test "literal workspace search is ordered, owned, and only reads checked UTF-8 text" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    try dir.writeFile(t.io, .{ .sub_path = "z.txt", .data = "[Äx] [ÄX]\n[äx]\r\n[Äx]" });
    try dir.createDirPath(t.io, "a/.git");
    try dir.writeFile(t.io, .{ .sub_path = "a/.git/hidden", .data = "[Äx]" });
    try dir.writeFile(t.io, .{ .sub_path = "a/more.txt", .data = "\xef\xbb\xbf[ÄX]\r\nother" });
    try dir.writeFile(t.io, .{ .sub_path = "a/invalid", .data = "[Äx]\xff" });
    try dir.writeFile(t.io, .{ .sub_path = "a/binary", .data = "[Äx]\x00" });
    try dir.writeFile(t.io, .{ .sub_path = "ignored", .data = "[Äx]" });

    var result = blk: {
        var model = try modelIn(tmp, .{ .ignore_names = &.{"ignored"} });
        defer model.deinit();
        break :blk try model.search("[Äx]", null);
    };
    defer result.deinit();
    try t.expect(!result.limited);
    try t.expectEqual(@as(usize, 4), result.hits.len);
    try t.expectEqualStrings("a/more.txt", result.hits[0].path);
    try t.expectEqual(@as(usize, 0), result.hits[0].line);
    try t.expectEqualStrings("[ÄX]", result.hits[0].excerpt);
    try t.expectEqualStrings("z.txt", result.hits[1].path);
    try t.expectEqual(@as(usize, 0), result.hits[1].line);
    try t.expectEqualStrings("[Äx] [ÄX]", result.hits[1].excerpt);
    try t.expectEqualStrings("z.txt", result.hits[2].path);
    try t.expectEqual(@as(usize, 1), result.hits[2].line);
    try t.expectEqual(@as(usize, 2), result.hits[3].line);
}

test "[integration] workspace search does not duplicate matches through a file link" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "z.txt", .data = "needle" });
    try @import("test_policy").link("workspace search", tmp.dir, "z.txt", "alias", .file);
    var model = try modelIn(tmp, .{});
    defer model.deinit();
    var result = try model.search("needle", null);
    defer result.deinit();
    try t.expectEqual(@as(usize, 1), result.hits.len);
    try t.expectEqualStrings("z.txt", result.hits[0].path);
}

test "workspace search caps hits, preserves UTF-8 excerpts, and honors cancellation" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    // The excerpt's byte bounds split multibyte characters around a distant match.
    var line: [3 * 1365 + 6 + 3 * 1400 + 1 + 7 * max_hits]u8 = undefined;
    var offset: usize = 0;
    for ([_][]const u8{ "界", "Needle", "界", "\n", "needle\n" }, [_]usize{ 1365, 1, 1400, 1, max_hits }) |text, count| {
        for (0..count) |_| {
            @memcpy(line[offset..][0..text.len], text);
            offset += text.len;
        }
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.txt", .data = &line });
    var model = try modelIn(tmp, .{});
    defer model.deinit();

    var result = try model.search("needle", null);
    defer result.deinit();
    try t.expect(result.limited);
    try t.expectEqual(@as(usize, max_hits), result.hits.len);
    try t.expectEqual(@as(usize, max_hits - 1), result.hits[max_hits - 1].line);
    const first = result.hits[0].excerpt;
    try t.expect(first.len <= max_excerpt and std.unicode.utf8ValidateSlice(first));
    try t.expect(std.mem.indexOf(u8, first, "Needle") != null);
    const canceled: std.atomic.Value(bool) = .init(true);
    try t.expectError(error.Canceled, model.search("needle", &canceled));
    try t.expectError(error.InvalidUtf8, model.search("\xff", null));
    const too_long: [contract.max_search_query + 1]u8 = @splat('x');
    try t.expectError(error.TooLarge, model.search(&too_long, null));
}

test "search context stays bounded and includes neighboring lines" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "context.txt", .data = "before\n界needle界\nafter\nlast" });
    var model = try modelIn(tmp, .{});
    defer model.deinit();
    var result = try findWithOptions(&model, "needle", null, .{ .context_lines = 1 });
    defer result.deinit();
    try t.expectEqual(@as(usize, 1), result.hits.len);
    try t.expectEqualStrings("before\n界needle界\nafter", result.hits[0].context);
    try t.expectEqual(@as(usize, 1), result.hits[0].context_before);
    try t.expect(std.unicode.utf8ValidateSlice(result.hits[0].context));
}

test "workspace search options filter ignored paths and report Unicode match columns" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".gitignore", .data = "ignored\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "visible", .data = "préélan 😀 ÉLAN!\nÉLAN_\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "ignored", .data = "élan" });
    var model = try modelIn(tmp, .{});
    defer model.deinit();
    const match: matcher.Options = .{ .regex = true, .smartcase = true, .whole_word = true };
    var indexed = try findWithOptions(&model, "él[ae]n", null, .{ .match = match });
    defer indexed.deinit();
    try t.expectEqual(@as(usize, 1), indexed.hits.len);
    try t.expectEqual(@as(usize, 10), indexed.hits[0].column);
    var all = try findWithOptions(&model, "él[ae]n", null, .{ .match = match, .include_ignored = true });
    defer all.deinit();
    try t.expectEqual(@as(usize, 2), all.hits.len);
    try t.expectEqualStrings("ignored", all.hits[0].path);
    try t.expectError(error.InvalidRegex, findWithOptions(&model, "[", null, .{ .match = match }));
}

test "workspace search skips an oversized file without losing later hits" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const oversized: [max_file_bytes + 1]u8 = @splat('x');
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a-oversized", .data = &oversized });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "b-text", .data = "needle" });
    var model = try modelIn(tmp, .{});
    defer model.deinit();
    var result = try model.search("needle", null);
    defer result.deinit();
    try t.expect(result.limited);
    try t.expectEqual(@as(usize, 1), result.hits.len);
    try t.expectEqualStrings("b-text", result.hits[0].path);
}
