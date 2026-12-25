//! Applies language compatibility and debugger preferences to registered DAP profiles.
const Config = @import("autocode_settings").Config;
const Adapter = @import("autocode_debugger_trace").session.Adapter;

pub const Choices = struct {
    allowed: Adapter.Set = .empty,
    preferred: ?Adapter = null,

    fn add(self: *Choices, adapter: Adapter, required: ?Adapter) void {
        if (!adapter.supports(.launch) or
            (if (required) |profile|
                adapter != profile and !(adapter == .browser and profile == .node)
            else
                !adapter.native() or adapter == .delve)) return;
        self.allowed.insert(adapter);
        if (self.preferred == null) self.preferred = adapter;
    }
};

/// The first compatible configured debugger is preferred; an empty list disables launch.
pub fn launchChoices(config: *const Config, path: []const u8) Choices {
    const language = config.matchLanguage(path) orelse return .{};
    const required: ?Adapter = switch (language.definition.grammar) {
        .python => .python,
        .csharp => .dotnet,
        .go => .delve,
        .javascript, .typescript, .tsx => .node,
        else => null,
    };
    var choices: Choices = .{};
    if (config.editor.get(.debuggers, language.definition.name)) |value| {
        for (value.names) |name| {
            if (Adapter.byName(name)) |adapter| choices.add(adapter, required);
        }
    } else {
        for (Adapter.registered) |adapter| choices.add(adapter, required);
    }
    return choices;
}

/// Recheck the selected profile when preparing or retaining a session.
pub fn allows(config: *const Config, path: []const u8, adapter: Adapter) bool {
    return launchChoices(config, path).allowed.contains(if (adapter == .browser) .node else adapter);
}
