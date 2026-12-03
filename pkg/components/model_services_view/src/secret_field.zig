//! Write-only credential draft. Bounded paste, no copy, undo or accessibility value.
const std = @import("std");
const ui = @import("zigui_ui");

pub const max_bytes = 4096;

pub const Field = struct {
    bytes: [max_bytes]u8 = undefined,
    len: usize = 0,
    invalid: bool = false,

    pub fn value(self: *const Field) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn clear(self: *Field) void {
        wipe(self.bytes[0..self.len]);
        self.len = 0;
        self.invalid = false;
    }

    /// Keep secret bytes out of frame nodes entirely. The mask has constant length.
    pub fn draw(self: *Field, c: *ui.Context, label: []const u8, enabled: bool) bool {
        return self.drawWithHint(c, label, label, enabled);
    }

    pub fn drawWithHint(self: *Field, c: *ui.Context, label: []const u8, placeholder: []const u8, enabled: bool) bool {
        const m = c.theme.controls;
        c.key("api-key-input");
        const field = ui.div(c).wFull().shrink(0).p(m.gap).clip().rounded(c.theme.radius)
            .bg(c.theme.content_background orelse c.theme.background);
        defer field.end();
        const focused = enabled and field.interact(.{ .name = label, .cursor = .text }).focused;
        if (enabled) c.node(field.index).semantic = .{ .textbox = .{ .value = null, .multiline = false } };
        _ = field.border(if (focused) c.theme.focus else c.theme.border, m.stroke);
        var submit = false;
        if (focused) {
            const typed = c.input.text();
            if (typed.len != 0) {
                if (!plainToken(typed) or typed.len > self.bytes.len - self.len) {
                    self.invalid = true;
                } else if (!self.invalid) {
                    @memcpy(self.bytes[self.len..][0..typed.len], typed);
                    self.len += typed.len;
                }
                c.changed = true;
            }
            for (c.input.keys()) |event| {
                if (event.key == .v and event.mods == (ui.input.Mods{ .ctrl = true })) {
                    var scratch: [8192]u8 = undefined;
                    defer wipe(&scratch);
                    var arena = std.heap.FixedBufferAllocator.init(&scratch);
                    if (c.clipboard) |clip| if (clip.read(arena.allocator())) |clipboard_text| {
                        const pasted = std.mem.trim(u8, clipboard_text, " \t\r\n");
                        if (!plainToken(pasted) or pasted.len > self.bytes.len - self.len) {
                            self.invalid = true;
                        } else if (!self.invalid) {
                            @memcpy(self.bytes[self.len..][0..pasted.len], pasted);
                            self.len += pasted.len;
                        }
                        c.changed = true;
                    };
                    continue;
                }
                if (event.mods.ctrl or event.mods.alt or event.mods.super) continue;
                switch (event.key) {
                    .escape, .delete => {
                        self.clear();
                        submit = false;
                    },
                    .backspace => {
                        if (!self.invalid and self.len != 0) {
                            self.len -= 1;
                            wipe(self.bytes[self.len..][0..1]);
                        }
                    },
                    .enter => submit = true,
                    else => continue,
                }
                c.changed = true;
            }
        }
        ui.text(c, if (self.len == 0) placeholder else "••••••••", .{ .color = c.theme.muted, .truncate = true });
        return submit and self.len != 0 and !self.invalid;
    }
};

pub fn plainToken(bytes: []const u8) bool {
    for (bytes) |b| if (b < 0x21 or b > 0x7e) return false;
    return true;
}

pub fn wipe(bytes: []u8) void {
    const volatile_bytes: [*]volatile u8 = bytes.ptr;
    for (0..bytes.len) |i| volatile_bytes[i] = 0;
}
