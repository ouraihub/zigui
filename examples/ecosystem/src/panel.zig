const ui = @import("zigui_ui");
const seats = @import("seats.zig");

pub const size: ui.Size = .{ .w = 440, .h = 300 };

/// Owned exclusively by the window thread. Only intents leave the view.
pub const Panel = struct {
    port: u16,
    reserved: u32,
    pending: ?seats.Intent = null,
    failure: ?seats.Failure = null,

    pub fn view(self: *Panel) ui.View {
        return ui.View.init(self, draw);
    }

    fn draw(self: *Panel, c: *ui.Context) void {
        const col = ui.div(c).column().sizeFull().center().gap(14).bg(c.theme.background);
        defer col.end();
        ui.text(c, "Workshop seats", .{ .weight = .bold, .size = 18 });
        ui.textf(c, .{ .size = 30, .weight = .bold }, "{d} of {d} reserved", .{ self.reserved, seats.capacity });
        ui.progress(c, "Occupancy", @as(f32, @floatFromInt(self.reserved)) / seats.capacity);
        {
            const row = ui.div(c).row().gap(10);
            defer row.end();
            if (ui.button(c, "Reserve", .{ .variant = .primary }).clicked) self.pending = .reserve;
            if (ui.button(c, "Release", .{}).clicked) self.pending = .release;
        }
        const message = if (self.failure) |err| switch (err) {
            error.Full => "Full. Release a seat to try again.",
            error.Empty => "No seats to release.",
        } else "Shared with the local HTTP service";
        ui.text(c, message, .{ .color = if (self.failure != null) c.theme.accent else c.theme.muted });
        ui.textf(c, .{ .mono = true }, "http://127.0.0.1:{d}/seats", .{self.port});
    }
};
