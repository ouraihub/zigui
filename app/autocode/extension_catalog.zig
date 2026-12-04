//! Extension packages shipped next to the Windows workbench.
const std = @import("std");
const Row = @import("autocode_shell").extensions_page.Row;

const Bundled = struct { row: Row, digest: [32]u8 };

fn language(comptime id: []const u8, comptime name: []const u8, comptime version: []const u8, comptime description: []const u8, comptime syntax: bool, comptime server: bool, comptime sha: []const u8) Bundled {
    return .{ .row = .{
        .id = id,
        .name = name,
        .version = version,
        .description = description,
        .enabled = false,
        .installed = false,
        .bundled = true,
        .themes = false,
        .languages = syntax,
        .language_servers = server,
    }, .digest = digest(sha) };
}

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
    language("c-cpp", "C / C++", "0.1.0", "C and C++ highlighting, local clangd, and native debugging with LLDB DAP or CodeLLDB.", true, true, "5c51e88826be1c237a6a26db3809cf8bee488227520964a3104f66adb7ea09d1"),
    language("csharp", "C#", "0.1.0", "C# highlighting and an optional locally installed csharp-ls language server.", true, true, "dff5748edad9ad06f039e471cf535034ffd69e0f1708e7af1e46e370897a58c8"),
    language("python", "Python", "0.1.0", "Python highlighting and optional lint diagnostics from a local Ruff language server.", true, true, "9b454d92f4f6d30322b1f09126345649dbf1706bdcb8b507e29565e036f64418"),
    language("typescript", "TypeScript", "0.1.0", "TypeScript and TSX highlighting.", true, false, "5eeb96a3083be8e9bc7b7208aa1370a87890c3ab88127cd4c4be43b481815093"),
    language("css", "CSS", "0.1.0", "CSS highlighting.", true, false, "92419622713a87a96f669a19d3dc9d73ef73688b51c74861eea037c81e5467a5"),
    language("svelte", "Svelte", "0.2.11", "Svelte syntax highlighting and an optional local language server.", true, true, "bcf7cb3b8ab4c1bd51d6a8b11c5704f26ce1af7cba47e0478d01651a1c8571ff"),
    language("tailwindcss", "Tailwind CSS", "0.14.29", "Optional local Tailwind CSS IntelliSense for supported editor languages.", false, true, "14db52b5f96f181808ff6d0f97a0af0c65935c3a90d7ff1e9f860438a5c3536e"),
    language("astro", "Astro", "0.2.2", "Astro 5 component syntax highlighting and an optional local language server.", true, true, "ca7009f9cb1464426cf51843ad50793231b8934f3c0207723cf151673b6f02d1"),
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
    @setEvalBranchQuota(10000);
    var bytes: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, hex) catch unreachable;
    return bytes;
}
