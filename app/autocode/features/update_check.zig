//! Checks the official GitHub release metadata. Never opens a link or fetches an asset.
const std = @import("std");
const builtin = @import("builtin");
const base = @import("zigui_base");
const http = @import("zigui_net").http;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Version = std.SemanticVersion;

pub const current_version: []const u8 = @import("autocode_update_options").version;
const installed_version = parseVersion(current_version) catch @compileError("invalid build.zig.zon version");
const latest_url = "https://api.github.com/repos/ouraihub/zigui/releases/latest";
const timeout_ms = 8_000;
const max_response_bytes = 256 * 1024;
const max_tag_bytes = 128;
const headers: []const http.Header = &.{
    .{ .name = "Accept", .value = "application/vnd.github+json" },
};

pub const Status = union(enum) {
    idle,
    checking,
    unavailable,
    no_published_release,
    up_to_date,
    update_available: ReleaseTag,
};

/// Owned, validated SemVer tag (optionally prefixed by `v`). Not a URL.
pub const ReleaseTag = struct {
    bytes: [max_tag_bytes]u8 = @splat(0),
    len: u8 = 0,

    pub fn slice(self: *const ReleaseTag) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// UI-thread state. Start only when automatic checks are enabled and the host is live.
/// The allocator must be thread-safe; keep `io` and the waker target alive until deinit.
pub const Checker = struct {
    gpa: Allocator,
    io: Io,
    status: Status = .idle,
    job: ?*Job = null,

    pub fn init(gpa: Allocator, io: Io) Checker {
        return .{ .gpa = gpa, .io = io };
    }

    /// Starts one request; repeated calls while running are ignored.
    pub fn start(self: *Checker, waker: base.Waker) void {
        self.startWith(waker, fetch);
    }

    fn startWith(self: *Checker, waker: base.Waker, request: *const fn (*Job) Status) void {
        if (self.job != null) return;
        self.status = .unavailable; // Allocation or thread creation can fail.
        const job = self.gpa.create(Job) catch return;
        job.* = .{ .gpa = self.gpa, .io = self.io, .waker = waker };
        job.thread = std.Thread.spawn(.{}, Job.run, .{ job, request }) catch {
            self.gpa.destroy(job);
            return;
        };
        self.job = job;
        self.status = .checking;
    }

    /// Drain after a wake (before building the next frame). Returns true on completion.
    pub fn poll(self: *Checker) bool {
        const job = self.job orelse return false;
        if (!job.complete.load(.acquire)) return false;
        self.status = job.result;
        self.join(job);
        return true;
    }

    /// Discard any result and join before invalidating the waker target.
    pub fn cancel(self: *Checker) void {
        if (self.job) |job| {
            job.token.cancel();
            self.join(job);
        }
        self.status = .idle;
    }

    pub fn deinit(self: *Checker) void {
        self.cancel();
    }

    fn join(self: *Checker, job: *Job) void {
        job.thread.join();
        self.gpa.destroy(job);
        self.job = null;
    }
};

const Job = struct {
    gpa: Allocator,
    io: Io,
    waker: base.Waker,
    token: base.CancelToken = .{},
    thread: std.Thread = undefined,
    complete: std.atomic.Value(bool) = .init(false),
    result: Status = undefined,

    fn run(self: *Job, request: *const fn (*Job) Status) void {
        self.result = request(self);
        self.complete.store(true, .release);
        if (!self.token.isCanceled()) self.waker.wake();
    }
};

fn fetch(job: *Job) Status {
    var storage: [max_response_bytes]u8 = undefined;
    var body = std.ArrayList(u8).initBuffer(&storage);
    const sink: http.ChunkSink = .{ .ptr = &body, .on_chunk = appendChunk };
    const status = http.streamDirect(job.gpa, job.io, .{
        .url = latest_url,
        .headers = headers,
        .cancel = &job.token,
        .timeout_ms = timeout_ms,
    }, sink) catch return .unavailable;
    return classify(job.gpa, installed_version, status, body.items);
}

fn appendChunk(ctx: *anyopaque, chunk: []const u8) http.ChunkSink.Action {
    const body: *std.ArrayList(u8) = @ptrCast(@alignCast(ctx));
    body.appendSliceBounded(chunk) catch return .stop;
    return .more;
}

const TagName = struct {
    value: []const u8,

    pub fn jsonParse(gpa: Allocator, source: anytype, options: std.json.ParseOptions) !TagName {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        return switch (try source.nextAllocMax(gpa, options.allocate.?, max_tag_bytes)) {
            .string, .allocated_string => |value| .{ .value = value },
            else => error.UnexpectedToken,
        };
    }
};

fn parseVersion(text: []const u8) !Version {
    // Zig's numeric parser permits separators; strict SemVer does not.
    if (std.mem.findScalar(u8, text, '_') != null) return error.InvalidVersion;
    const version = try Version.parse(text);
    if (version.pre) |pre| {
        var identifiers = std.mem.splitScalar(u8, pre, '.');
        while (identifiers.next()) |id| {
            // Version.order assumes parseUnsigned never overflows, including on an
            // alphanumeric identifier with a very long run of leading digits.
            _ = std.fmt.parseUnsigned(usize, id, 10) catch |err| switch (err) {
                error.Overflow => return error.InvalidVersion,
                error.InvalidCharacter => continue,
            };
        }
    }
    return version;
}

fn classify(gpa: Allocator, installed: Version, status: std.http.Status, body: []const u8) Status {
    switch (status) {
        // GitHub's fixed /releases/latest endpoint returns 404 when there is no stable release.
        .not_found => return .no_published_release,
        .ok => {},
        else => return .unavailable,
    }
    const Metadata = struct { tag_name: TagName, draft: bool, prerelease: bool };
    const parsed = std.json.parseFromSlice(Metadata, gpa, body, .{ .ignore_unknown_fields = true }) catch return .unavailable;
    defer parsed.deinit();
    const release = parsed.value;
    var tag: ReleaseTag = .{};
    if (release.draft or release.prerelease) return .unavailable;
    const name = release.tag_name.value;
    if (name.len > max_tag_bytes) return .unavailable;
    const version = std.mem.cutPrefix(u8, name, "v") orelse name;
    const latest = parseVersion(version) catch return .unavailable;
    if (latest.order(installed) != .gt) return .up_to_date;
    @memcpy(tag.bytes[0..name.len], name);
    tag.len = @intCast(name.len);
    return .{ .update_available = tag };
}

const testing = std.testing;

fn fixture(comptime tag: []const u8) []const u8 {
    return "{\"tag_name\":\"" ++ tag ++ "\",\"draft\":false,\"prerelease\":false,\"html_url\":\"https://example.invalid\"}";
}

test "latest release metadata reports only a newer SemVer tag" {
    const current = try Version.parse("1.2.3+local");
    inline for (.{ "v1.2.3", "1.2.3+remote", "1.2.3-rc.1", "1.2.2", "1.1.99" }) |tag| {
        try testing.expect(classify(testing.allocator, current, .ok, fixture(tag)) == .up_to_date);
    }
    const newer = classify(testing.allocator, current, .ok, fixture("v1.10.0"));
    try testing.expect(newer == .update_available);
    try testing.expectEqualStrings("v1.10.0", newer.update_available.slice());
    const prerelease = try Version.parse("2.0.0-rc.10");
    try testing.expect(classify(testing.allocator, prerelease, .ok, fixture("2.0.0-rc.2")) == .up_to_date);
    try testing.expect(classify(testing.allocator, prerelease, .ok, fixture("2.0.0")) == .update_available);
    const oversized: [40]u8 = @splat('9');
    try testing.expect(classify(testing.allocator, prerelease, .ok, fixture("2.0.0-" ++ oversized ++ "a")) == .unavailable);
}

test "no published release is distinct from unavailable" {
    const gpa = testing.allocator;
    try testing.expect(classify(gpa, installed_version, .not_found, "{\"message\":\"Not Found\"}") == .no_published_release);
    for ([_]std.http.Status{ .moved_permanently, .forbidden, .too_many_requests, .service_unavailable }) |status| {
        try testing.expect(classify(gpa, installed_version, status, fixture("v99.0.0")) == .unavailable);
    }
    const long_tag: [128]u8 = @splat('9');
    inline for (.{ "v1.2", "v01.2.3", "v1_0.2.3", "not-semver", "v" ++ long_tag }) |tag| {
        try testing.expect(classify(gpa, installed_version, .ok, fixture(tag)) == .unavailable);
    }
    for ([_][]const u8{
        "{",
        "{\"tag_name\":3,\"draft\":false,\"prerelease\":false}",
        "{\"tag_name\":[57,57,46,48,46,48],\"draft\":false,\"prerelease\":false}",
        "{\"tag_name\":\"v99.0.0\",\"tag_name\":\"v1.0.0\",\"draft\":false,\"prerelease\":false}",
        "{\"tag_name\":\"v99.0.0\",\"draft\":false}",
        "{\"tag_name\":\"v99.0.0\",\"draft\":true,\"prerelease\":false}",
        "{\"tag_name\":\"v99.0.0\",\"draft\":false,\"prerelease\":true}",
    }) |body| try testing.expect(classify(gpa, installed_version, .ok, body) == .unavailable);
}

test "release stream stops at the response bound" {
    var storage: [4]u8 = undefined;
    var body = std.ArrayList(u8).initBuffer(&storage);
    try testing.expectEqual(.more, appendChunk(&body, "12"));
    try testing.expectEqual(.more, appendChunk(&body, "34"));
    try testing.expectEqual(.stop, appendChunk(&body, "5"));
    try testing.expectEqualStrings("1234", body.items);
}

test "pre-canceled release check returns unavailable before sending a Windows GET" {
    if (comptime builtin.os.tag != .windows) return;
    var job: Job = .{ .io = testing.io, .gpa = testing.allocator, .waker = undefined };
    job.token.cancel();
    try testing.expect(fetch(&job) == .unavailable);
}

test "release worker wakes the host, publishes on poll, and cancels without a network request" {
    const Local = struct {
        fn check(job: *Job) Status {
            return classify(job.gpa, installed_version, .not_found, "");
        }
        fn checkCanceled(job: *Job) Status {
            while (!job.token.isCanceled()) job.io.sleep(.fromMilliseconds(1), .awake) catch return .unavailable;
            return .up_to_date;
        }
        fn wake(ctx: *anyopaque) void {
            const event: *Io.Event = @ptrCast(@alignCast(ctx));
            event.set(testing.io);
        }
    };
    var event: Io.Event = .unset;
    var checker: Checker = .init(testing.allocator, testing.io);
    defer checker.deinit();
    const waker: base.Waker = .{ .ptr = &event, .wakeFn = Local.wake };
    checker.startWith(waker, Local.check);
    const first = checker.job;
    checker.startWith(waker, Local.check);
    try testing.expect(first == checker.job);
    try testing.expect(checker.status == .checking);
    try event.waitTimeout(testing.io, .{ .deadline = .fromNow(testing.io, .{ .raw = .fromMilliseconds(1000), .clock = .awake }) });
    try testing.expect(checker.poll());
    try testing.expect(checker.status == .no_published_release);
    try testing.expect(!checker.poll());
    checker.startWith(waker, Local.checkCanceled);
    checker.cancel();
    try testing.expect(checker.status == .idle);
    try testing.expect(!checker.poll());
}
