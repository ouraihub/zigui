const std = @import("std");
const Scene = @import("zigui_forma_scene").Scene;
const Invariants = @import("zigui_forma_mesh").Invariants;
const Allocator = std.mem.Allocator;
const Json = std.json.Stringify;
const Writer = std.Io.Writer;

pub fn write(gpa: Allocator, scene: *const Scene, observation: *const Scene.Observation, out: *Writer) Writer.Error!void {
    var text: Writer.Allocating = .init(gpa);
    defer text.deinit();
    try observation.writeText(&text.writer);
    try Json.value(.{
        .ok = observation.ok,
        .elapsed_ms = observation.elapsed_ms,
        .text = text.written(),
        .parts = Parts{ .gpa = gpa, .scene = scene },
    }, .{}, out);
}

const Parts = struct {
    gpa: Allocator,
    scene: *const Scene,

    pub fn jsonStringify(self: Parts, json: *Json) Writer.Error!void {
        try json.beginObject();
        for (self.scene.partList()) |part| {
            var inv = Invariants.compute(self.gpa, &part.mesh) catch return error.WriteFailed;
            defer inv.deinit(self.gpa);
            try json.objectField(part.name);
            try json.write(MeshReport{ .inv = &inv });
        }
        try json.endObject();
    }
};

pub const MeshReport = struct {
    inv: *const Invariants,

    pub fn jsonStringify(self: MeshReport, json: *Json) Writer.Error!void {
        try json.beginObject();
        inline for (@typeInfo(Invariants).@"struct".field_names) |name| {
            const value = @field(self.inv.*, name);
            try json.objectField(name);
            if (comptime std.mem.eql(u8, name, "tags")) {
                try json.beginObject();
                for (value) |tag| {
                    try json.objectField(tag.name);
                    try json.write(tag.count);
                }
                try json.endObject();
            } else if (@TypeOf(value) == f64) {
                try json.write(finite(value));
            } else if (@TypeOf(value) == [3]f64) {
                try json.write([3]?f64{ finite(value[0]), finite(value[1]), finite(value[2]) });
            } else try json.write(value);
        }
        try json.endObject();
    }
};

fn finite(value: f64) ?f64 {
    return if (std.math.isFinite(value)) value else null;
}
