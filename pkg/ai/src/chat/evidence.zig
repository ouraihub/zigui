//! Citation metadata only. Never open a URL or treat a server search as a local tool.
const std = @import("std");
const common = @import("response.zig");
const field = common.field;
const Decoder = common.Decoder;
const Value = std.json.Value;
const Error = @import("../types.zig").Error;

fn items(value: Value) []const Value {
    return if (value == .array) value.array.items else &.{};
}

fn text(value: Value) []const u8 {
    return if (value == .string) value.string else "";
}

fn tagged(value: Value, kind: []const u8) bool {
    return std.mem.eql(u8, text(field(value, "type")), kind);
}

fn valid(url: []const u8) bool {
    if (url.len > 4096) return false;
    for (url) |c| if (c <= ' ' or c >= 127 or c == '\\') return false;
    const uri = std.Uri.parse(url) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") and
        !std.ascii.eqlIgnoreCase(uri.scheme, "http")) return false;
    if (uri.user != null or uri.password != null or uri.port == 0) return false;
    const name = (uri.host orelse return false).percent_encoded;
    if (name.len == 0 or std.mem.findScalar(u8, name, '%') != null) return false;
    if (name[0] == '[' and name[name.len - 1] == ']') {
        _ = std.Io.net.Ip6Address.parse(name[1 .. name.len - 1], 0) catch return false;
    } else std.Io.net.HostName.validate(name) catch return false;
    return true;
}

pub const Evidence = struct {
    remaining: usize = 16 * 1024,

    pub fn add(self: *Evidence, d: *Decoder, value: Value, kind: []const u8) Error!void {
        if (!tagged(value, kind)) return;
        const url = text(field(value, "url"));
        if (!valid(url)) return;
        const a = d.arena.allocator();
        const entry = for (d.citations.items) |*prior| {
            if (std.mem.eql(u8, prior.url, url)) break prior;
        } else new: {
            if (d.citations.items.len == 32 or url.len > self.remaining) return;
            self.remaining -= url.len;
            try d.citations.append(a, .{ .url = try a.dupe(u8, url), .title = "" });
            break :new &d.citations.items[d.citations.items.len - 1];
        };
        if (entry.title.len != 0) return;
        const title = text(field(value, "title"));
        var len = @min(title.len, 512, self.remaining);
        while (len > 0 and len < title.len and title[len] & 0xc0 == 0x80) len -= 1;
        if (std.mem.findScalar(u8, title[0..len], 0) != null) return;
        entry.title = try a.dupe(u8, title[0..len]);
        self.remaining -= len;
    }

    pub fn part(self: *Evidence, d: *Decoder, block: Value) Error!void {
        if (tagged(block, "output_text")) {
            for (items(field(block, "annotations"))) |v| try self.add(d, v, "url_citation");
        } else if (tagged(block, "text")) {
            for (items(field(block, "citations"))) |v|
                try self.add(d, v, "web_search_result_location");
        } else if (tagged(block, "web_search_tool_result")) {
            for (items(field(block, "content"))) |v| try self.add(d, v, "web_search_result");
        }
    }

    pub fn item(self: *Evidence, d: *Decoder, value: Value) Error!void {
        if (tagged(value, "web_search_call")) {
            for (items(field(field(value, "action"), "sources"))) |v| try self.add(d, v, "url");
        } else if (tagged(value, "message")) {
            for (items(field(value, "content"))) |v| try self.part(d, v);
        }
    }
};
