//! Bounded Windows Imaging Component decoder for avatars and workspace illustrations.
const std = @import("std");
const ui = @import("zigui_ui");

const Allocator = std.mem.Allocator;
const GUID = std.os.windows.GUID;
const Hr = i32;
const Self = *anyopaque;

pub const Error = Allocator.Error || error{ Unsupported, TooLarge, Corrupt, DecodeFailed };

const max_compressed = 512 * 1024;
const max_source_side = 512;
const max_output_side = 128;
const clsctx_inproc_server = 1;
const coinit_apartmentthreaded = 2;
const changed_mode: Hr = @bitCast(@as(u32, 0x80010106));
const wic_decode_metadata_cache_on_load: u32 = 0x1;

const clsid_wic_imaging_factory = GUID.parse("{cacaf262-9370-4615-a13b-9f5539da4c0a}");
const iid_wic_imaging_factory = GUID.parse("{ec5ec8a9-c395-4314-9c77-54d7a935ff70}");
const wic_pixel_format_32bpp_pbgra = GUID.parse("{6fddc324-4e03-4bfe-b185-3d77768dc910}");
const clsid_png_decoder = GUID.parse("{389ea17b-5078-4cde-b6ef-25c15175c751}");
const clsid_jpeg_decoder = GUID.parse("{9456a480-e88b-43ea-9e73-0b2d9b71b1ca}");
const iid_bitmap_decoder = GUID.parse("{9edde9e7-8dee-47ea-99df-e6faf2ed44bf}");

const FactoryVtbl = extern struct {
    query: *const anyopaque,
    add_ref: *const anyopaque,
    release: *const fn (Self) callconv(.winapi) u32,
    create_decoder_from_filename: *const anyopaque,
    create_decoder_from_stream: *const fn (Self, Self, ?*const GUID, u32, *?Self) callconv(.winapi) Hr,
    create_decoder_from_file_handle: *const anyopaque,
    create_component_info: *const anyopaque,
    create_decoder: *const anyopaque,
    create_encoder: *const anyopaque,
    create_palette: *const anyopaque,
    create_format_converter: *const fn (Self, *?Self) callconv(.winapi) Hr,
};

const DecoderVtbl = extern struct {
    query: *const anyopaque,
    add_ref: *const anyopaque,
    release: *const fn (Self) callconv(.winapi) u32,
    query_capability: *const anyopaque,
    initialize: *const fn (Self, Self, u32) callconv(.winapi) Hr,
    get_container_format: *const anyopaque,
    get_decoder_info: *const anyopaque,
    copy_palette: *const anyopaque,
    get_metadata_query_reader: *const anyopaque,
    get_preview: *const anyopaque,
    get_color_contexts: *const anyopaque,
    get_thumbnail: *const anyopaque,
    get_frame_count: *const anyopaque,
    get_frame: *const fn (Self, u32, *?Self) callconv(.winapi) Hr,
};

const SourceVtbl = extern struct {
    query: *const anyopaque,
    add_ref: *const anyopaque,
    release: *const fn (Self) callconv(.winapi) u32,
    get_size: *const fn (Self, *u32, *u32) callconv(.winapi) Hr,
    get_pixel_format: *const anyopaque,
    get_resolution: *const anyopaque,
    copy_palette: *const anyopaque,
    copy_pixels: *const fn (Self, ?*const WicRect, u32, u32, [*]u8) callconv(.winapi) Hr,
};

const ConverterVtbl = extern struct {
    query: *const anyopaque,
    add_ref: *const anyopaque,
    release: *const fn (Self) callconv(.winapi) u32,
    get_size: *const fn (Self, *u32, *u32) callconv(.winapi) Hr,
    get_pixel_format: *const anyopaque,
    get_resolution: *const anyopaque,
    copy_palette: *const anyopaque,
    copy_pixels: *const fn (Self, ?*const WicRect, u32, u32, [*]u8) callconv(.winapi) Hr,
    initialize: *const fn (Self, Self, *const GUID, u32, ?Self, f64, u32) callconv(.winapi) Hr,
    can_convert: *const anyopaque,
};

const WicRect = extern struct { x: i32, y: i32, width: i32, height: i32 };

extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) Hr;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "ole32" fn CoCreateInstance(*const GUID, ?*anyopaque, u32, *const GUID, *?Self) callconv(.winapi) Hr;
extern "shlwapi" fn SHCreateMemStream([*]const u8, u32) callconv(.winapi) ?Self;

fn vtable(comptime T: type, object: Self) *const T {
    const slot: *const *const T = @ptrCast(@alignCast(object));
    return slot.*;
}

fn release(object: ?Self) void {
    if (object) |o| _ = vtable(struct {
        query: *const anyopaque,
        add_ref: *const anyopaque,
        release: *const fn (Self) callconv(.winapi) u32,
    }, o).release(o);
}

pub fn decode(gpa: Allocator, bytes: []const u8) Error!ui.Pixmap {
    return decodeAny(gpa, bytes, false);
}

/// Provider imports additionally accept GIF and ICO through WIC. Git avatars
/// intentionally remain PNG/JPEG-only because they come from a narrower trust path.
pub fn decodeProvider(gpa: Allocator, bytes: []const u8) Error!ui.Pixmap {
    return decodeAny(gpa, bytes, true);
}

fn decodeAny(gpa: Allocator, bytes: []const u8, allow_extended: bool) Error!ui.Pixmap {
    if (bytes.len > max_compressed) return error.TooLarge;
    const limit: u32 = if (allow_extended) 1024 else max_source_side;
    var bitmap = try decodeBitmap(gpa, bytes, allow_extended, limit, limit * limit);
    defer bitmap.deinit(gpa);
    const width = bitmap.w;
    const height = bitmap.h;
    const source = std.mem.sliceAsBytes(bitmap.data);
    return cropAvatar(gpa, width, height, source);
}

/// Decode a local PNG, JPEG or first GIF frame. Retain the image aspect ratio and alpha.
pub fn decodeDocument(gpa: Allocator, bytes: []const u8) Error!ui.Pixmap {
    if (bytes.len > 8 << 20) return error.TooLarge;
    return decodeBitmap(gpa, bytes, true, 8192, 4 << 20);
}

fn decodeBitmap(
    gpa: Allocator,
    bytes: []const u8,
    allow_extended: bool,
    limit: u32,
    pixels: u32,
) Error!ui.Pixmap {
    const png = bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n");
    const jpeg = bytes.len >= 3 and bytes[0] == 0xff and bytes[1] == 0xd8 and bytes[2] == 0xff;
    const gif = bytes.len >= 6 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"));
    const ico = bytes.len >= 6 and std.mem.readInt(u16, bytes[0..2], .little) == 0 and std.mem.readInt(u16, bytes[2..4], .little) == 1;
    if ((!allow_extended and !png and !jpeg) or (allow_extended and !png and !jpeg and !gif and !ico)) return error.Unsupported;
    const init = CoInitializeEx(null, coinit_apartmentthreaded);

    if (init < 0 and init != changed_mode) return error.DecodeFailed;
    defer if (init >= 0) CoUninitialize();

    const stream = SHCreateMemStream(bytes.ptr, @intCast(bytes.len)) orelse return error.OutOfMemory;
    defer release(stream);

    var factory: ?Self = null;
    if (CoCreateInstance(&clsid_wic_imaging_factory, null, clsctx_inproc_server, &iid_wic_imaging_factory, &factory) < 0)
        return error.DecodeFailed;
    defer release(factory);
    const fv = vtable(FactoryVtbl, factory.?);

    var decoder: ?Self = null;
    if (fv.create_decoder_from_stream(factory.?, stream, null, wic_decode_metadata_cache_on_load, &decoder) < 0)
        return error.Corrupt;
    defer release(decoder);
    const dv = vtable(DecoderVtbl, decoder.?);

    var frame: ?Self = null;
    if (dv.get_frame(decoder.?, 0, &frame) < 0) return error.Corrupt;
    defer release(frame);

    var width: u32 = 0;
    var height: u32 = 0;
    if (vtable(SourceVtbl, frame.?).get_size(frame.?, &width, &height) < 0) return error.Corrupt;
    if (width == 0 or height == 0 or width > limit or height > limit or
        @as(u64, width) * height > pixels) return error.TooLarge;
    var bitmap = try ui.Pixmap.init(gpa, width, height);
    errdefer bitmap.deinit(gpa);
    const source = std.mem.sliceAsBytes(bitmap.data);

    var converter: ?Self = null;
    if (fv.create_format_converter(factory.?, &converter) < 0) return error.DecodeFailed;
    defer release(converter);
    const cv = vtable(ConverterVtbl, converter.?);
    if (cv.initialize(converter.?, frame.?, &wic_pixel_format_32bpp_pbgra, 0, null, 0, 0) < 0) return error.Corrupt;
    if (cv.copy_pixels(converter.?, null, width * 4, @intCast(source.len), source.ptr) < 0)
        return error.Corrupt;

    return bitmap;
}

fn cropAvatar(gpa: Allocator, width: u32, height: u32, source: []const u8) Error!ui.Pixmap {
    const side: u32 = @min(max_output_side, @min(width, height));
    var result = try ui.Pixmap.init(gpa, side, side);
    errdefer result.deinit(gpa);
    const crop = @min(width, height);
    const left = (width - crop) / 2;
    const top = (height - crop) / 2;
    // Widen before multiplying: @min can otherwise infer an integer sized for 128.
    const diameter: i32 = @intCast(side);
    const radius2 = diameter * diameter;
    const stride: usize = width;
    const output_side: usize = side;
    const crop_side: usize = crop;
    for (result.data, 0..) |*pixel, index| {
        const x = index % output_side;
        const y = index / output_side;
        const dx = @as(i32, @intCast(2 * x + 1)) - diameter;
        const dy = @as(i32, @intCast(2 * y + 1)) - diameter;
        if (dx * dx + dy * dy > radius2) continue;
        const sx = left + x * crop_side / output_side;
        const sy = top + y * crop_side / output_side;
        const at = (sy * stride + sx) * 4;
        pixel.* = std.mem.readInt(u32, source[at..][0..4], .little);
    }
    return result;
}

test "Git avatar PNG bounds and circular alpha" {
    var source = try ui.Pixmap.init(std.testing.allocator, 384, 256);
    defer source.deinit(std.testing.allocator);
    source.fill(0xff1450a0);
    const encoded = try ui.png.encode(std.testing.allocator, source);
    defer std.testing.allocator.free(encoded);

    var avatar = try decode(std.testing.allocator, encoded);
    defer avatar.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 128), avatar.w);
    try std.testing.expectEqual(@as(u32, 128), avatar.h);
    try std.testing.expectEqual(@as(u32, 0), avatar.at(0, 0));
    try std.testing.expectEqual(@as(u32, 0xff1450a0), avatar.at(64, 64));
    try std.testing.expectError(error.Unsupported, decode(std.testing.allocator, "GIF89a"));
    const oversized: [max_compressed + 1]u8 = @splat(0);
    try std.testing.expectError(error.TooLarge, decode(std.testing.allocator, &oversized));
}

test "Git avatar JPEG signature is accepted by the format gate" {
    try std.testing.expectError(error.Corrupt, decode(std.testing.allocator, "\xff\xd8\xff\xe0"));
}
