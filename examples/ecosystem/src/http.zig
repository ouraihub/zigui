const portico = @import("portico");
const seats = @import("seats.zig");

const Controller = struct {
    pub const routes = .{
        portico.get("/seats", read),
        portico.post("/seats/reserve", reserve),
    };

    const Reply = portico.json(struct { reserved: u32, capacity: u32 = seats.capacity });

    fn read(service: *seats.Seats) Reply {
        return .{ .value = .{ .reserved = service.count() } };
    }

    fn reserve(service: *seats.Seats) portico.Error!Reply {
        const count = service.apply(.reserve) catch return error.Conflict;
        return .{ .value = .{ .reserved = count } };
    }
};

const spec: portico.Spec = .{ .beans = &.{seats.Seats} };
pub const Server = portico.App(spec, portico.collectRoutes(spec, &.{Controller}));
