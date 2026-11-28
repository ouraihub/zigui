//! Basic controls, shared by the desktop demo and deterministic scene tests.
const ui = @import("zigui_ui");

const pixels = [_]u32{
    0xff2563eb, 0xff2563eb, 0xff60a5fa, 0xff60a5fa,
    0xff2563eb, 0x80203060, 0x80203060, 0xff60a5fa,
    0xff60a5fa, 0x80203060, 0x80203060, 0xff2563eb,
    0xff60a5fa, 0xff60a5fa, 0xff2563eb, 0xff2563eb,
};

pub const Gallery = struct {
    enabled: bool = false,
    level: f32 = 0.4,
    mode: usize = 0,

    pub fn view(self: *Gallery, c: *ui.Context) void {
        const m = c.theme.controls;
        const panel = ui.div(c).column().wFull().p(m.gap).gap(m.gap).bg(c.theme.background);
        defer panel.end();
        ui.divider(c);
        ui.text(c, "Basic controls", .{ .weight = .semibold });
        _ = ui.toggle(c, "Enabled", &self.enabled);
        ui.slider(c, "Level", &self.level);
        ui.progress(c, "Level progress", self.level);
        ui.segmented(c, "Mode", &.{ "Auto", "Manual" }, &self.mode);
        const media = ui.div(c).row().itemsCenter().gap(m.gap);
        defer media.end();
        ui.icon(c, .check, "Check icon");
        const size = m.icon_size * 2;
        // The built-in square has exactly 4×4 pixels.
        ui.image(c, .{ .w = 4, .h = 4, .pixels = &pixels }, "Color tile", .{
            .width = .{ .px = size },
            .height = .{ .px = size },
        }) catch unreachable;
    }
};
