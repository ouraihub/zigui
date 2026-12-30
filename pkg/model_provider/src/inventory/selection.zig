//! One already-selected chat route. No key bytes, I/O, catalog downloads or fallback routes.
const std = @import("std");
const validation = @import("validation.zig");
const Protocol = @import("protocol.zig").Protocol;

/// Saved rates per million tokens. Missing fields are not zero prices.
pub const Tier = struct {
    min_input_tokens: u32,
    input: ?f64,
    output: ?f64,
    cache_read: ?f64 = null,
    cache_write: ?f64 = null,
};

pub const Pricing = struct {
    currency: enum { USD, CNY },
    tiers: []const Tier,

    /// Returns the rate for this input count, not a charge or a currency conversion.
    pub fn rate(self: Pricing, tokens: u32) !Tier {
        if (self.tiers.len == 0 or self.tiers.len > 8 or self.tiers[0].min_input_tokens != 0)
            return error.InvalidPricing;
        var result = self.tiers[0];
        for (self.tiers, 0..) |tier, i| {
            if (i > 0 and tier.min_input_tokens <= self.tiers[i - 1].min_input_tokens)
                return error.InvalidPricing;
            for ([_]?f64{ tier.input, tier.output, tier.cache_read, tier.cache_write }) |price| {
                if (price) |value| {
                    if (!std.math.isFinite(value) or value < 0 or value > 1_000_000)
                        return error.InvalidPricing;
                }
            }
            if (tokens >= tier.min_input_tokens) result = tier;
        }
        return result;
    }
};

/// A host can restrict any capability. Missing declarations may inherit exact metadata.
pub const Features = struct {
    streaming: ?bool = null,
    tools: ?bool = null,
    vision: ?bool = null,
    audio: ?bool = null,
    video: ?bool = null,
    reasoning: ?bool = null,
};

pub const Profile = struct {
    features: Features = .{},
    efforts: ?u7 = null,
    context_window: ?u32 = null,
    max_input: ?u32 = null,
    max_output: ?u32 = null,
    pricing: ?Pricing = null,

    /// Reserve the requested output before accepting an input budget.
    pub fn inputBudget(self: Profile, output: u32) !?u32 {
        if (output == 0 or output > (self.max_output orelse std.math.maxInt(u32)))
            return error.InvalidOutputBudget;
        const window = self.context_window orelse return self.max_input;
        if (window <= output) return error.InvalidOutputBudget;
        return @min(window - output, self.max_input orelse window);
    }
};

/// Optional unique lookup result, scoped to a protocol by the host. No fuzzy ID matching.
pub const Reference = struct { id: []const u8, protocol: Protocol, profile: Profile };

/// The host supplies one enabled provider and model, never an array to fail over across.
/// A file route is identified by its stored URL. Named endpoints own their own keys.
pub const Route = struct {
    revision: u64,
    url: []const u8,
    protocol: Protocol,
    model: []const u8,
    binding: union(enum) {
        file: struct { provider_id: u32, key_id: u32 },
        endpoint: struct {
            provider_id: []const u8,
            id: []const u8,
            credential: union(enum) {
                enabled: struct { endpoint_id: []const u8, id: []const u8 },
                all_disabled,
                missing,
                anonymous,
            },
        },
    },
};

/// Strings and tiers borrow the input snapshot. Re-resolve on revision or scope changes.
pub const Target = struct { route: Route, profile: Profile };

/// Resolve host declarations over a unique reference. A hard restriction always wins.
pub fn resolve(
    route: Route,
    declared: Profile,
    reference: ?Reference,
    denied: std.EnumSet(std.meta.FieldEnum(Features)),
) !Target {
    try validation.baseUrl(route.url);
    try validation.model(route.model);
    switch (route.binding) {
        .file => |file| if (file.provider_id == 0 or file.key_id == 0) return error.InvalidBinding,
        .endpoint => |ep| {
            if (ep.provider_id.len == 0 or ep.id.len == 0) return error.InvalidBinding;
            switch (ep.credential) {
                .enabled => |key| if (key.id.len == 0 or !std.mem.eql(u8, key.endpoint_id, ep.id))
                    return error.InvalidBinding,
                .missing => return error.ProviderKeyMissing,
                .all_disabled => return error.KeysDisabled,
                .anonymous => {},
            }
        },
    }
    var defaults: Profile = .{};
    if (reference) |ref| {
        if (ref.protocol == route.protocol and std.mem.eql(u8, ref.id, route.model))
            defaults = ref.profile;
    }
    var profile = declared;
    inline for (@typeInfo(Features).@"struct".field_names) |name| {
        const value = &@field(profile.features, name);
        if (denied.contains(@field(std.meta.FieldEnum(Features), name))) {
            value.* = false;
        } else if (value.* == null) value.* = @field(defaults.features, name);
    }
    if (profile.features.reasoning == false) {
        profile.efforts = 0;
    } else if (profile.efforts == null) profile.efforts = defaults.efforts;
    if (profile.context_window == null) profile.context_window = defaults.context_window;
    if (profile.max_input == null) profile.max_input = defaults.max_input;
    if (profile.max_output == null) profile.max_output = defaults.max_output;
    if (profile.pricing == null) profile.pricing = defaults.pricing;
    return .{ .route = route, .profile = profile };
}

test "a reference cannot enable a restricted feature or match a different model or protocol" {
    const t = std.testing;
    const route: Route = .{
        .revision = 4,
        .binding = .{ .file = .{ .provider_id = 4, .key_id = 2 } },
        .url = "https://relay.invalid/team",
        .model = "chat",
        .protocol = .openai_chat,
    };
    var ref: Reference = .{ .id = "chat", .protocol = .openai_chat, .profile = .{
        .features = .{ .tools = true, .vision = true, .reasoning = true, .audio = true },
        .efforts = 127,
        .context_window = 8192,
        .max_output = 2048,
    } };
    const target = try resolve(route, .{
        .features = .{ .tools = false, .reasoning = true },
        .max_input = 7000,
    }, ref, .initOne(.reasoning));
    const profile = target.profile;
    try t.expect(profile.features.tools == false and profile.features.vision == true);
    try t.expect(profile.features.reasoning == false and profile.efforts == 0);
    try t.expect(profile.features.audio == true and profile.features.video == null);
    try t.expectEqual(7000, (try profile.inputBudget(1024)).?);
    try t.expectEqual(6144, (try profile.inputBudget(2048)).?);
    try t.expectError(error.InvalidOutputBudget, profile.inputBudget(2049));
    ref.protocol = .anthropic_messages;
    try t.expect((try resolve(route, .{}, ref, .empty)).profile.efforts == null);
    ref.protocol = route.protocol;
    ref.id = "Chat";
    try t.expect((try resolve(route, .{}, ref, .empty)).profile.features.tools == null);
}

test "a disabled or foreign endpoint key cannot authorize even an anonymous-capable host" {
    const t = std.testing;
    var route: Route = .{
        .revision = 7,
        .url = "http://127.0.0.1:8899",
        .protocol = .openai_chat,
        .model = "m",
        .binding = .{ .endpoint = .{ .provider_id = "p", .id = "a", .credential = .missing } },
    };
    try t.expectError(error.ProviderKeyMissing, resolve(route, .{}, null, .empty));
    route.binding.endpoint.credential = .all_disabled;
    try t.expectError(error.KeysDisabled, resolve(route, .{}, null, .empty));
    route.binding.endpoint.credential = .{ .enabled = .{ .endpoint_id = "b", .id = "k" } };
    try t.expectError(error.InvalidBinding, resolve(route, .{}, null, .empty));
    route.binding.endpoint.credential = .anonymous;
    const target = try resolve(route, .{}, null, .empty);
    try t.expect(target.route.binding.endpoint.credential == .anonymous);
}

test "invalid prices in later tiers cannot be hidden behind the first quote" {
    const t = std.testing;
    var tiers = [_]Tier{
        .{ .min_input_tokens = 0, .input = 1, .output = 2 },
        .{ .min_input_tokens = 0, .input = 2, .output = 4 },
    };
    const pricing: Pricing = .{ .currency = .USD, .tiers = &tiers };
    try t.expectError(error.InvalidPricing, pricing.rate(0));
    tiers[1].min_input_tokens = 10;
    tiers[1].cache_write = -1;
    try t.expectError(error.InvalidPricing, pricing.rate(0));
}
