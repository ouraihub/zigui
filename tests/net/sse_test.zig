//! SSE conformance examples and fragmentation-invariance fuzz coverage.
const std = @import("std");
const net = @import("zigui_net");
const t = std.testing;
const Sse = net.Sse;

const sample = "\xef\xbb\xbf: keepalive\r\n" ++
    "id: 17\rretry: 250\nevent: delta\r\n" ++
    "data:  café\ndata: world\r\n\r\n" ++
    "id: bad\x00id\nretry: +20\ndata\n\n" ++
    "id:\nevent: unused\n\ndata: reset\r\r" ++
    "data: unfinished\n";

fn expectEvent(expected: net.Event, actual: net.Event) !void {
    try t.expectEqualStrings(expected.data, actual.data);
    try t.expectEqualStrings(expected.event, actual.event);
    try t.expectEqualStrings(expected.id, actual.id);
}

test "SSE fields, BOM and CRLF across individual byte feeds" {
    var parser = Sse.init(t.allocator);
    defer parser.deinit();
    const expected: []const net.Event = &.{
        .{ .data = " café\nworld", .event = "delta", .id = "17" },
        .{ .data = "", .event = "message", .id = "17" },
        .{ .data = "reset", .event = "message", .id = "" },
    };
    var index: usize = 0;
    for (sample, 0..) |_, i| {
        var it = parser.feed(sample[i..][0..1]);
        while (try it.next()) |event| {
            try t.expect(index < expected.len);
            try expectEvent(expected[index], event);
            index += 1;
        }
    }
    try t.expectEqual(expected.len, index);
    try t.expectEqual(@as(?u64, 250), parser.retryMilliseconds());
}

test "SSE replaces malformed UTF-8, but preserves an interior BOM" {
    var parser = Sse.init(t.allocator);
    defer parser.deinit();
    var it = parser.feed("event: \xf0\x90!\nid: \xff\ndata: \xef\xbb\xbf\xe0\x80\n\n");
    try expectEvent(.{
        .data = "\u{feff}\u{fffd}\u{fffd}",
        .event = "\u{fffd}!",
        .id = "\u{fffd}",
    }, (try it.next()).?);
    try t.expectEqual(null, try it.next());
}

test "SSE accepts 4 MiB and rejects aggregate and unfinished line overflow" {
    const payload = try t.allocator.alloc(u8, Sse.max_event_bytes + 11);
    defer t.allocator.free(payload);
    @memset(payload, 'a');
    {
        var parser = Sse.init(t.allocator);
        defer parser.deinit();
        var prefix = parser.feed("data: ");
        try t.expectEqual(null, try prefix.next());
        var full = parser.feed(payload[0..Sse.max_event_bytes]);
        try t.expectEqual(null, try full.next());
        var finish = parser.feed("\n\ndata: ok\n\n");
        try t.expectEqual(Sse.max_event_bytes, (try finish.next()).?.data.len);
        try t.expectEqualStrings("ok", (try finish.next()).?.data);
        try t.expectEqual(null, try finish.next());
    }
    {
        var parser = Sse.init(t.allocator);
        defer parser.deinit();
        var prefix = parser.feed("data:\n" ++ "data:");
        try t.expectEqual(null, try prefix.next());
        var full = parser.feed(payload[0..Sse.max_event_bytes]);
        try t.expectEqual(null, try full.next());
        var finish = parser.feed("\n");
        try t.expectError(error.EventTooLarge, finish.next());
    }
    {
        var parser = Sse.init(t.allocator);
        defer parser.deinit();
        var oversized = parser.feed(payload);
        try t.expectError(error.EventTooLarge, oversized.next());
    }
}

test "SSE releases parser buffers after allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, parseAllocating, .{});
}

fn parseAllocating(allocator: std.mem.Allocator) !void {
    var parser = Sse.init(allocator);
    defer parser.deinit();
    var it = parser.feed(sample);
    try t.expectEqualStrings(" café\nworld", (try it.next()).?.data);
    while (try it.next()) |_| {}
}

test "fuzz SSE one feed versus arbitrary splits" {
    try t.fuzz({}, fuzzOne, .{ .corpus = &.{
        seed(sample),
        seed("data: \xf0\x9f\r\n\r\nid:\n\ndata:\n\n"),
        seed("data: one\r\rdata:two\r\n\r\n:comment\revent: ignored\r\n"),
    } });
}

fn seed(comptime bytes: []const u8) []const u8 {
    // Smith slice length (little-endian u32), payload, then the split seed (u64).
    return comptime seed_bytes: {
        var seed_data: [4 + bytes.len + 8]u8 = @splat(0);
        std.mem.writeInt(u32, seed_data[0..4], bytes.len, .little);
        @memcpy(seed_data[4..][0..bytes.len], bytes);
        seed_data[4 + bytes.len] = 1;
        const result = seed_data;
        break :seed_bytes &result;
    };
}

fn fuzzOne(_: void, smith: *t.Smith) !void {
    var buffer: [4096]u8 = undefined;
    const bytes = buffer[0..smith.sliceWithHash(&buffer, 1)];
    try compareFragments(bytes, smith.valueWithHash(u64, 2));
}

test "random SSE payloads and fragment boundaries agree with a whole feed" {
    const fields = [_][]const u8{ "data: ", "event: ", "id: ", "retry: ", ": ", "" };
    const endings = [_][]const u8{ "\n", "\r", "\r\n" };
    var generator = std.Random.DefaultPrng.init(0x5e5e);
    const random = generator.random();
    for (0..1024) |_| {
        var buffer: [512]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        for (0..16) |_| {
            if (random.boolean()) {
                try writer.writeAll(fields[random.uintLessThan(usize, fields.len)]);
                var payload: [12]u8 = undefined;
                random.bytes(&payload);
                try writer.writeAll(payload[0..random.uintLessThan(usize, payload.len + 1)]);
            }
            try writer.writeAll(endings[random.uintLessThan(usize, endings.len)]);
        }
        try compareFragments(writer.buffered(), random.int(u64));
    }
}

fn compareFragments(bytes: []const u8, prng_seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(prng_seed);
    var whole = Sse.init(t.allocator);
    defer whole.deinit();
    var fragmented = Sse.init(t.allocator);
    defer fragmented.deinit();
    var expected = whole.feed(bytes);
    var remaining = bytes;
    while (remaining.len != 0) {
        const n = 1 + prng.random().uintLessThan(usize, @min(remaining.len, 37));
        var it = fragmented.feed(remaining[0..n]);
        while (try it.next()) |event| {
            try expectEvent((try expected.next()) orelse return error.ExtraEvent, event);
            try t.expect(std.unicode.utf8ValidateSlice(event.data));
            try t.expect(std.unicode.utf8ValidateSlice(event.event));
            try t.expect(std.unicode.utf8ValidateSlice(event.id));
        }
        remaining = remaining[n..];
    }
    try t.expectEqual(null, try expected.next());
    try t.expectEqual(whole.retryMilliseconds(), fragmented.retryMilliseconds());
}
