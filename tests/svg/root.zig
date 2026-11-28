//! Independent consumer tests for the public SVG icon renderer.
const std = @import("std");
const svg = @import("zigui_svg");
const t = std.testing;
const gpa = t.allocator;

fn alpha(px: u32) u8 {
    return @truncate(px >> 24);
}

fn at(image: svg.Image, x: u32, y: u32) u32 {
    return image.pixels[y * image.w + x];
}

test "fills a rectangle exactly and anti-aliases a circle edge" {
    const image = try svg.render(gpa,
        \\<svg viewBox="0 0 16 16"><rect x="4" y="4" width="8" height="8" fill="#ff0000"/>
        \\<circle cx="8" cy="8" r="2.5" fill="#0000ff" fill-opacity="0.5"/></svg>
    , 16, 16, svg.Color.black);
    defer image.deinit(gpa);
    try t.expectEqual(@as(u32, 0), at(image, 1, 1));
    try t.expectEqual(@as(u32, 0xffff0000), at(image, 4, 4));
    try t.expectEqual(@as(u32, 0xffff0000), at(image, 11, 11));
    try t.expectEqual(@as(u32, 0), at(image, 12, 12));
    const center = at(image, 8, 8);
    try t.expectEqual(@as(u8, 0xff), alpha(center));
    try t.expect((center & 0xff) > 0x70 and (center & 0xff) < 0x90); // half blue over red
    // The circle's edge pixel is partially covered.
    const edge = at(image, 10, 8);
    try t.expect((edge & 0xff) > 0 and (edge & 0xff) < 0x80);
}

test "viewBox scales, transforms compose, currentColor follows the caller" {
    const source =
        \\<svg width="16" height="16" viewBox="0 0 8 8" xmlns="http://www.w3.org/2000/svg">
        \\<g transform="translate(4 0)"><path d="M0 0h4v4H0z" fill="currentColor"/></g></svg>
    ;
    const image = try svg.render(gpa, source, 32, 32, .{ .r = 0, .g = 1, .b = 0 });
    defer image.deinit(gpa);
    try t.expectEqual(@as(u32, 0xff00ff00), at(image, 20, 4));
    try t.expectEqual(@as(u32, 0), at(image, 4, 4));
    try t.expectEqual(@as(u32, 0), at(image, 20, 20));
}

test "strokes draw outlines; even-odd leaves holes" {
    const image = try svg.render(gpa,
        \\<svg viewBox="0 0 16 16" fill="none"><rect x="2" y="2" width="12" height="12" stroke="black" stroke-width="2"/>
        \\<path fill-rule="evenodd" fill="black" d="M5 5h6v6H5zM7 7h2v2H7z"/></svg>
    , 16, 16, svg.Color.black);
    defer image.deinit(gpa);
    try t.expectEqual(@as(u8, 0xff), alpha(at(image, 1, 8)));
    try t.expectEqual(@as(u8, 0), alpha(at(image, 3, 8)));
    try t.expectEqual(@as(u8, 0xff), alpha(at(image, 5, 8)));
    try t.expectEqual(@as(u8, 0), alpha(at(image, 7, 7)));
}

test "rejects unsafe or unsupported content" {
    const bad = [_][]const u8{
        "<svg><script>alert(1)</script></svg>",
        "<svg><image href=\"http://example.com/a.png\"/></svg>",
        "<svg><use href=\"other.svg#a\"/></svg>",
        "<svg><path fill=\"url(#g)\" d=\"M0 0h1v1z\"/></svg>",
        "<!DOCTYPE svg [<!ENTITY x \"y\">]><svg/>",
        "<html/>",
        "<svg><path d=\"M0 0 L\"/></svg>",
    };
    for (bad) |source| {
        if (svg.check(gpa, source)) |_| {
            std.debug.print("accepted: {s}\n", .{source});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "renders every Rust Autocode file icon when the reference checkout is present" {
    const dir_path = "E:/workspace/autocode-dev/autocode/assets/icons/file_icons";
    var dir = std.Io.Dir.cwd().openDir(t.io, dir_path, .{ .iterate = true }) catch return error.SkipZigTest;
    defer dir.close(t.io);
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(t.io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".svg")) continue;
        const bytes = try dir.readFileAlloc(t.io, entry.name, gpa, .limited(svg.max_source_bytes));
        defer gpa.free(bytes);
        const image = svg.render(gpa, bytes, 32, 32, svg.Color.black) catch |err| {
            std.debug.print("{s}: {s}\n", .{ entry.name, @errorName(err) });
            return err;
        };
        defer image.deinit(gpa);
        var inked = false;
        for (image.pixels) |px| inked = inked or alpha(px) != 0;
        try t.expect(inked);
        count += 1;
    }
    try t.expect(count > 50);
}

test "linear gradients interpolate across the shape's bounding box" {
    const image = try svg.render(gpa,
        \\<svg viewBox="0 0 16 16"><defs><linearGradient id="g">
        \\<stop offset="0" stop-color="#ff0000"/><stop offset="1" stop-color="#0000ff"/>
        \\</linearGradient></defs><rect x="0" y="0" width="16" height="16" fill="url(#g)"/></svg>
    , 16, 16, svg.Color.black);
    defer image.deinit(gpa);
    const left = at(image, 0, 8);
    const right = at(image, 15, 8);
    try t.expect(((left >> 16) & 0xff) > 0xe0 and (left & 0xff) < 0x20);
    try t.expect(((right >> 16) & 0xff) < 0x20 and (right & 0xff) > 0xe0);
    const middle = at(image, 8, 8);
    try t.expect(((middle >> 16) & 0xff) > 0x60 and ((middle >> 16) & 0xff) < 0xa0);
}
