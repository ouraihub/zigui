//! Product-selected engine packages. Installation and launch use this same catalog.
const packages = @import("zigui_package_install");
const Backend = @import("autocode_agent_events").Backend;

pub const directory = "agent_engines";

pub fn spec(backend: Backend) packages.Spec {
    return switch (backend) {
        .pi => .{ .id = "pi", .package = "@earendil-works/pi-coding-agent", .version = "1.4.0", .bin = "pi" },
        .omp => .{ .id = "omp", .package = "@oh-my-pi/pi-coding-agent", .version = "18.14.2", .bin = "omp" },
        .dsh => .{ .id = "dsh", .package = "@deepseek-ai/dsh", .version = "0.2.1-rc.5", .bin = "dsh" },
    };
}

pub fn runtime(backend: Backend) []const u8 {
    return if (backend == .omp) "bun.exe" else "node.exe";
}
