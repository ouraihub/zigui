const std = @import("std");
const Protocol = @import("protocol.zig").Protocol;
const strings = @import("strings.zig");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const max_lines = 8;
pub const max_models = 1024;
const max_url_bytes = 2048;
const max_model_bytes = 256;
const model_suffix = "/v1/models";

const png_prefix = "png:";
const max_png_bytes = 512 * 1024;
pub const max_avatar_bytes = png_prefix.len + std.base64.standard.Encoder.calcSize(max_png_bytes);

pub fn avatar(scratch: Allocator, value: ?[]const u8) !void {
    const text = value orelse return;
    if (!std.mem.startsWith(u8, text, png_prefix)) {
        if (text.len == 0 or text.len > 128) return error.InvalidProviderAvatar;
        for (text) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return error.InvalidProviderAvatar;
        return;
    }
    if (text.len > max_avatar_bytes) return error.InvalidProviderAvatar;
    const encoded = text[png_prefix.len..];
    const decoder = std.base64.standard.Decoder;
    const len = decoder.calcSizeForSlice(encoded) catch return error.InvalidProviderAvatar;
    if (len < 33 or len > max_png_bytes) return error.InvalidProviderAvatar;
    const png = try scratch.alloc(u8, len);
    defer scratch.free(png);
    decoder.decode(png, encoded) catch return error.InvalidProviderAvatar;
    if (!std.mem.startsWith(u8, png, "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR")) return error.InvalidProviderAvatar;
    const width = std.mem.readInt(u32, png[16..20], .big);
    const height = std.mem.readInt(u32, png[20..24], .big);
    if (width == 0 or height == 0 or @max(width, height) > 1024) return error.InvalidProviderAvatar;
}

pub fn name(value: []const u8) error{InvalidProviderName}!void {
    if (value.len == 0 or value.len > 64 * 4 or std.mem.trim(u8, value, " \t\r\n").len == 0)
        return error.InvalidProviderName;
    const count = std.unicode.utf8CountCodepoints(value) catch return error.InvalidProviderName;
    if (count > 64) return error.InvalidProviderName;
    for (value) |c| if (c < ' ' or c == 0x7f) return error.InvalidProviderName;
}

pub fn keyLabel(value: []const u8) error{InvalidProviderKeyLabel}!void {
    if (value.len == 0) return;
    if (value.len > 128) return error.InvalidProviderKeyLabel;
    name(value) catch return error.InvalidProviderKeyLabel;
}

pub fn lines(items: []const []const u8) !void {
    if (items.len > max_lines) return error.InvalidProviderLines;
    for (items, 0..) |value, i| {
        try baseUrl(value);
        for (items[0..i]) |prior| {
            if (eql(u8, trimTrailingSlash(prior), trimTrailingSlash(value))) return error.DuplicateProviderLine;
        }
    }
}

/// Both sets of lines must already be validated. Existing origins may be removed,
/// reordered, or given new paths, but keys must not follow a new origin.
pub fn introducesOrigin(previous: []const []const u8, next: []const []const u8) bool {
    var origins: [max_lines]Origin = undefined;
    for (previous, origins[0..previous.len]) |line, *origin| origin.* = .fromLine(line);
    for (next) |line| {
        const target: Origin = .fromLine(line);
        for (origins[0..previous.len]) |prior| {
            if (target.https == prior.https and target.port == prior.port and std.ascii.eqlIgnoreCase(target.host, prior.host)) break;
        } else return true;
    }
    return false;
}

const Origin = struct {
    https: bool,
    host: []const u8,
    port: u16,

    fn fromLine(line: []const u8) Origin {
        const uri = std.Uri.parse(line) catch unreachable;
        const https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
        return .{ .https = https, .host = uri.host.?.percent_encoded, .port = uri.port orelse if (https) 443 else 80 };
    }
};

pub fn model(id: []const u8) error{InvalidModelId}!void {
    if (id.len == 0 or id.len > max_model_bytes or !std.unicode.utf8ValidateSlice(id))
        return error.InvalidModelId;
    if (id[0] == ' ' or id[id.len - 1] == ' ') return error.InvalidModelId;
    for (id) |c| if (c < ' ' or c == 0x7f) return error.InvalidModelId;
}

pub fn models(a: Allocator, ids: []const []const u8) !void {
    if (ids.len > max_models) return error.ProviderModelLimit;
    if (ids.len == 0) return;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(a);
    try seen.ensureTotalCapacity(a, @intCast(ids.len));
    for (ids) |id| {
        try model(id);
        if (seen.getOrPutAssumeCapacity(id).found_existing) return error.DuplicateModelId;
    }
}

pub fn baseUrl(base: []const u8) !void {
    _ = try checkedUrl(base, max_url_bytes);
}

pub fn modelsUrl(a: Allocator, base: []const u8, protocol: Protocol) ![]u8 {
    const checked = try checkedUrl(base, max_url_bytes);
    const trimmed = trimTrailingSlash(base);
    const path = trimTrailingSlash(base[checked.path_start..]);
    if (std.mem.endsWith(u8, path, "/models")) return a.dupe(u8, trimmed);
    const suffix = switch (protocol) {
        .openai_chat => if (std.mem.endsWith(u8, path, "/v1")) "/models" else model_suffix,
        .openai_responses => "/models",
        .anthropic_messages => if (hasV1Segment(path)) "/models" else model_suffix,
    };
    return std.mem.concat(a, u8, &.{ trimmed, suffix });
}

fn hasV1Segment(path: []const u8) bool {
    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |segment| if (eql(u8, segment, "v1")) return true;
    return false;
}

const Checked = struct { host_start: usize, host_end: usize, path_start: usize, pin_localhost: bool };
const UrlError = error{ InvalidProviderUrl, ProviderHttpsRequired };

fn checkedUrl(bytes: []const u8, limit: usize) UrlError!Checked {
    if (bytes.len == 0 or bytes.len > limit) return error.InvalidProviderUrl;
    for (bytes) |c| if (c <= ' ' or c >= 0x7f or c == '\\') return error.InvalidProviderUrl;
    const uri = std.Uri.parse(bytes) catch return error.InvalidProviderUrl;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null or uri.port == 0)
        return error.InvalidProviderUrl;
    const is_https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if (!is_https and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.InvalidProviderUrl;
    const host_component = uri.host orelse return error.InvalidProviderUrl;
    const host = host_component.percent_encoded;
    // Check the on-wire host. No percent escapes, user info or alternate IPv4 spellings
    // can qualify for the loopback HTTP exception.
    std.Io.net.HostName.validate(host) catch return error.InvalidProviderUrl;
    const host_start = uri.scheme.len + "://".len;
    const host_end = host_start + host.len;
    const path = uri.path.percent_encoded;
    const path_start = bytes.len - path.len;
    const port = bytes[host_end..path_start];
    if (port.len != 0) {
        if (port[0] != ':' or port.len == 1 or port.len > 6) return error.InvalidProviderUrl;
        for (port[1..]) |c| if (!std.ascii.isDigit(c)) return error.InvalidProviderUrl;
    }
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        const c = path[i];
        if (std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "/-._~!$&'()*+,;=:@", c) != null) continue;
        if (c != '%' or i + 2 >= path.len or !std.ascii.isHex(path[i + 1]) or !std.ascii.isHex(path[i + 2]))
            return error.InvalidProviderUrl;
        i += 2;
    }
    const pin_localhost = !is_https and (std.ascii.eqlIgnoreCase(host, "localhost") or std.ascii.eqlIgnoreCase(host, "localhost."));
    if (!is_https and !pin_localhost) {
        const ip = std.Io.net.Ip4Address.parse(host, 0) catch return error.ProviderHttpsRequired;
        if (ip.bytes[0] != 127) return error.ProviderHttpsRequired;
    }
    return .{ .host_start = host_start, .host_end = host_end, .path_start = path_start, .pin_localhost = pin_localhost };
}

pub const probe_buffer_size = max_url_bytes + model_suffix.len;
const after_id_prefix = "?after_id=";
pub const paged_probe_buffer_size = probe_buffer_size + after_id_prefix.len + max_model_bytes * 3;

/// Pin HTTP localhost before handing the URL to the network client so a hosts
/// file or name resolver cannot send its plaintext request off the machine.
pub fn probeUrl(buffer: *[probe_buffer_size]u8, url: []const u8) UrlError![]const u8 {
    return pinLocalhost(buffer, url, try checkedUrl(url, probe_buffer_size));
}

/// Only discovery calls this, with the result of `probeUrl` and an opaque
/// cursor from the previous Anthropic response.
pub fn pagedProbeUrl(buffer: *[paged_probe_buffer_size]u8, endpoint: []const u8, cursor: []const u8) error{InvalidProviderResponse}![]const u8 {
    std.debug.assert(endpoint.len <= probe_buffer_size);
    model(cursor) catch return error.InvalidProviderResponse;
    @memcpy(buffer[0..endpoint.len], endpoint);
    @memcpy(buffer[endpoint.len..][0..after_id_prefix.len], after_id_prefix);
    var end = endpoint.len + after_id_prefix.len;
    for (cursor) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.findScalar(u8, "-._~", byte) != null) {
            buffer[end] = byte;
            end += 1;
        } else {
            buffer[end] = '%';
            buffer[end + 1 ..][0..2].* = std.fmt.bytesToHex([1]u8{byte}, .upper);
            end += 3;
        }
    }
    return buffer[0..end];
}

fn pinLocalhost(buffer: *[probe_buffer_size]u8, url: []const u8, checked: Checked) []const u8 {
    if (!checked.pin_localhost) return url;
    return std.fmt.bufPrint(buffer, "{s}127.0.0.1{s}", .{
        url[0..checked.host_start], url[checked.host_end..],
    }) catch unreachable;
}

/// Validate a base URL and return a caller-owned copy with HTTP localhost pinned.
pub fn launchBaseUrl(a: Allocator, base: []const u8) ![]u8 {
    var buffer: [probe_buffer_size]u8 = undefined;
    return a.dupe(u8, pinLocalhost(&buffer, base, try checkedUrl(base, max_url_bytes)));
}

fn trimTrailingSlash(value: []const u8) []const u8 {
    return std.mem.trimEnd(u8, value, "/");
}

pub fn lineName(label: []const u8) error{InvalidProviderLineName}!void {
    if (!validPlainLabel(label, types.max_line_name_bytes)) return error.InvalidProviderLineName;
}

fn validPlainLabel(label: []const u8, max_bytes: usize) bool {
    if (label.len > max_bytes) return false;
    var it = (std.unicode.Utf8View.init(label) catch return false).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f) or cp == 0x2028 or cp == 0x2029) return false;
    }
    return true;
}

pub fn lineMetadata(item: types.Provider) !void {
    if (item.line_names) |names| {
        for (names.map.keys(), names.map.values()) |url, label| {
            if (strings.indexOf(item.lines, url) == null) return error.InvalidProviderConfig;
            try lineName(label);
        }
    }
    if (item.line_protocols) |protocols| {
        for (protocols.map.keys(), protocols.map.values()) |url, protocol| {
            if (protocol == .openai_chat or strings.indexOf(item.lines, url) == null) return error.InvalidProviderConfig;
        }
    }
}

pub fn modelSettings(settings: types.ModelSettings) !void {
    if (!validPlainLabel(settings.name, 128) or !validPlainLabel(settings.group, 128) or (settings.efforts & 0x80) != 0)
        return error.InvalidModelSettings;
}

pub fn modelMetadata(scratch: Allocator, item: types.Provider) !void {
    try models(scratch, item.models);
    if (item.model_metadata) |metadata| {
        var matches: usize = 0;
        for (item.models) |id| {
            if (metadata.map.get(id)) |saved| {
                try modelSettings(saved.settings());
                matches += 1;
            }
        }
        if (matches != metadata.map.count()) return error.InvalidProviderConfig;
    }
}
