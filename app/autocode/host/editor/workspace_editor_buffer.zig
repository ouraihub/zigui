//! Editable text and its last accepted disk version.
const std = @import("std");
const ui = @import("zigui_ui");
const files = @import("autocode_project").editor_file;
const recovery = @import("workspace_recovery.zig");
const Allocator = std.mem.Allocator;

pub const bom_bytes = "\xef\xbb\xbf";

pub const Buffer = struct {
    path: []u8,
    value: ui.EditBuffer,
    base: files.Digest,
    identity: ?files.Version,
    bom: bool,
    crlf: bool,
    existing_eol: bool = false,
    changed_at: u64 = 0,
    autosave_failed: bool = false,
    normalized_base: ?files.Digest = null,
    published: bool = false,
    generation: usize,
    revision: u64,
    journaled: bool = false,
    dirty: bool = false,

    pub fn init(gpa: Allocator, data: recovery.Draft, identity: ?files.Version, generation: usize) !Buffer {
        var field = ui.EditBuffer.init(gpa);
        errdefer field.deinit();
        field.max_bytes = files.max_bytes - (if (data.bom) bom_bytes.len else @as(usize, 0));
        field.reject_nul = true;
        field.crlf_budget = data.crlf;
        try field.setText(data.text);
        return .{ .path = try gpa.dupe(u8, data.path), .value = field, .base = data.base, .identity = identity, .bom = data.bom, .crlf = data.crlf, .generation = generation, .revision = field.revision };
    }

    pub fn deinit(self: *Buffer, gpa: Allocator) void {
        self.value.deinit();
        gpa.free(self.path);
    }

    pub fn record(self: *const Buffer) recovery.Draft {
        return .{ .path = self.path, .text = self.value.text(), .base = self.base, .bom = self.bom, .crlf = self.value.crlf_budget };
    }
};

/// Preserve BOM; uniform CRLF stays CRLF. Mixed and legacy CR line endings
/// normalize to LF on the first save. Untouched files are never rewritten.
pub fn normalize(gpa: Allocator, bytes: []const u8) !struct { text: []u8, bom: bool, crlf: bool } {
    const bom = std.mem.startsWith(u8, bytes, bom_bytes);
    const source = if (bom) bytes[bom_bytes.len..] else bytes;
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    try text.ensureTotalCapacityPrecise(gpa, source.len);
    var has_crlf = false;
    var has_other_eol = false;
    var i: usize = 0;
    while (i < source.len) : (i += 1) {
        const ch = source[i];
        switch (ch) {
            '\r' => {
                if (i + 1 < source.len and source[i + 1] == '\n') {
                    i += 1;
                    has_crlf = true;
                } else has_other_eol = true;
                text.appendAssumeCapacity('\n');
            },
            '\n' => {
                has_other_eol = true;
                text.appendAssumeCapacity(ch);
            },
            else => text.appendAssumeCapacity(ch),
        }
    }
    return .{ .text = try text.toOwnedSlice(gpa), .bom = bom, .crlf = has_crlf and !has_other_eol };
}
