//! Extension packages shipped next to the Windows workbench.
const std = @import("std");
const Row = @import("autocode_shell").extensions_page.Row;

const Bundled = struct { row: Row, digest: [32]u8 };
pub const bundled = [_]Bundled{
    .{ .row = .{
        .id = "catppuccin",
        .name = "Catppuccin",
        .version = "0.2.27",
        .description = "Latte, Frappé, Macchiato and Mocha for Autocode.",
        .authors = "Catppuccin",
        .enabled = false,
        .installed = false,
        .bundled = true,
    }, .digest = digest("8775f20a3adc1f118d2538fc1288e8959f7fe3c348bef99e3735ab8fd635c2f5") },
    .{ .row = .{
        .id = "zig",
        .name = "Zig",
        .version = "0.4.2",
        .description = "Zig and ZON syntax highlighting, with optional local ZLS.",
        .authors = "Allan Calix",
        .enabled = false,
        .installed = false,
        .bundled = true,
        .themes = false,
        .languages = true,
        .language_servers = true,
    }, .digest = digest("3abb5d95cbb929dfac06ba86570f20158d1a53806f60492023baf37b7f2846bb") },
    .{ .row = .{
        .id = "platformio",
        .name = "PlatformIO",
        .version = "0.0.2",
        .description = "PlatformIO configuration syntax highlighting.",
        .authors = "weirdo-adam",
        .enabled = false,
        .installed = false,
        .bundled = true,
        .themes = false,
        .languages = true,
    }, .digest = digest("de752a24c4944f2f8aa7891b33c767f3658fc7d278aef32a6bbc91204f80d4b8") },
    // Catppuccin/zed-icons v1.24.0, commit fe864c992c5da1e417e5897b741b7de9b90830e0.
    .{ .row = .{
        .id = "catppuccin-icons",
        .name = "Catppuccin Icons",
        .version = "1.24.0",
        .description = "File and folder icons in eight Catppuccin variants.",
        .authors = "Catppuccin",
        .enabled = false,
        .installed = false,
        .bundled = true,
        .themes = false,
        .icon_themes = true,
    }, .digest = digest("90fc31bd2ebc9731f96d4a106cfa542feeb2746e9ccf56609443c665be1609b3") },
    .{ .row = .{
        .id = "keil-task-in-autocode",
        .name = "Keil Task for Autocode",
        .version = "0.1.0",
        .description = "Build and rebuild local Keil µVision projects from Embedded Tasks. Requires an existing Keil installation.",
        .enabled = false,
        .installed = false,
        .bundled = true,
        .themes = false,
        .embedded_tasks = true,
    }, .digest = digest("8ee3e8a57cb0ed50292d3b72f44c085c5bddb9084fb12a7820d9a7ed86eb471a") },
};

fn digest(comptime hex: []const u8) [32]u8 {
    var bytes: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, hex) catch unreachable;
    return bytes;
}
