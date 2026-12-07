//! Built-in DAP profiles, shared by menus, configuration and session preparation.
const std = @import("std");

pub const Adapter = enum {
    llvm,
    codelldb,
    python,
    dotnet,
    delve,
    node,
    browser,

    pub const Set = std.EnumSet(Adapter);
    pub const Request = enum { launch, attach };
    /// Stable menu order, independent of display names.
    pub const registered = std.enums.values(Adapter);

    /// Display name used in menus and session titles.
    pub fn label(self: Adapter) []const u8 {
        return registry.get(self).label;
    }

    /// Default local executable name (without platform suffix).
    pub fn command(self: Adapter) []const u8 {
        return registry.get(self).command;
    }

    /// Protocol adapterID sent in the DAP initialize request.
    pub fn id(self: Adapter) []const u8 {
        return registry.get(self).id orelse self.command();
    }

    /// Whether the target is a native executable rather than a script or assembly.
    pub fn native(self: Adapter) bool {
        return registry.get(self).native;
    }

    /// Whether this profile implements the requested session flow.
    pub fn supports(self: Adapter, request: Request) bool {
        return switch (request) {
            .launch => self != .browser,
            .attach => registry.get(self).attach,
        };
    }

    /// Resolve case-insensitive configuration names and legacy aliases.
    pub fn byName(name: []const u8) ?Adapter {
        const eq = std.ascii.eqlIgnoreCase;
        for (registered) |adapter| {
            if (eq(name, @tagName(adapter)) or eq(name, adapter.id()) or
                eq(name, adapter.label()) or eq(name, adapter.command()) or
                eq(name, registry.get(adapter).alias orelse continue)) return adapter;
        }
        return null;
    }
};

const Profile = struct {
    label: []const u8,
    command: []const u8,
    id: ?[]const u8 = null,
    alias: ?[]const u8 = null,
    native: bool = false,
    attach: bool = false,
};

const registry = std.EnumArray(Adapter, Profile).init(.{
    .llvm = .{
        .label = "LLDB DAP",
        .command = "lldb-dap",
        .alias = "lldb",
        .native = true,
        .attach = true,
    },
    .codelldb = .{
        .label = "CodeLLDB",
        .command = "codelldb",
        .native = true,
        .attach = true,
    },
    .python = .{ .label = "Python (debugpy)", .command = "python", .id = "debugpy", .attach = true },
    .dotnet = .{
        .label = "C# (NetCoreDbg)",
        .command = "netcoredbg",
        .id = "coreclr",
        .attach = true,
    },
    .delve = .{
        .label = "Go (Delve)",
        .command = "dlv",
        .id = "go",
        .alias = "Delve",
        .native = true,
        .attach = true,
    },
    .node = .{
        .label = "JavaScript (Node.js)",
        .command = "node",
        .id = "pwa-node",
        .attach = true,
    },
    .browser = .{
        .label = "Browser (Chrome / Edge)",
        .command = "node",
        .id = "pwa-chrome",
        .attach = true,
    },
});
