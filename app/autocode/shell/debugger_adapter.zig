//! Adapter choices shared by the debugger form and Windows launch preparation.
pub const Adapter = enum {
    llvm,
    codelldb,
    python,
    dotnet,

    pub fn label(self: Adapter) []const u8 {
        return switch (self) {
            .llvm => "LLDB DAP",
            .codelldb => "CodeLLDB",
            .python => "Python (debugpy)",
            .dotnet => "C# (NetCoreDbg)",
        };
    }

    pub fn command(self: Adapter) []const u8 {
        return switch (self) {
            .llvm => "lldb-dap",
            .codelldb => "codelldb",
            .python => "python",
            .dotnet => "netcoredbg",
        };
    }

    pub fn id(self: Adapter) []const u8 {
        return switch (self) {
            .python => "debugpy",
            .dotnet => "coreclr",
            else => self.command(),
        };
    }

    pub fn native(self: Adapter) bool {
        return self == .llvm or self == .codelldb;
    }
};
