//! Provider avatar choices and a bounded, frame-safe raster cache.
const std = @import("std");
const ui = @import("zigui_ui");

const Allocator = std.mem.Allocator;
const max_cached = 256;
const max_avatar_bytes = 512 * 1024;

pub const Choice = struct { id: []const u8, label: []const u8 };

const names = [_][]const u8{
    "302ai",        "abacus",     "aihubmix",      "anthropic",   "azureai",    "baidu",      "cloudflare", "cohere",           "deepseek",       "google",       "groq",           "mistral",  "ollama",   "openai",      "openrouter",   "qwen",       "silicon",   "fireworks",  "moonshot",      "jina",
    "3min-top",     "ai-only",    "ai-studio",     "ai21",        "aionlabs",   "alayanew",   "allenai",    "ant-afu",          "application",    "arcee-ai",     "aws-bedrock",    "baai",     "baichuan", "baidu-cloud", "bailian",      "bfl",        "bocha",     "bolt-new",   "burncloud",     "bytedance",
    "canva",        "cephalon",   "cerebras",      "claude-code", "comfyui",    "composio",   "coze",       "dangbei",          "dashscope",      "databricks",   "deepcogito",     "desearch", "devv",     "dify",        "dmxapi",       "doc2x",      "dola",      "dolphin-ai", "doubao",        "duck",
    "essential-ai", "exa",        "felo",          "firecrawl",   "flowith",    "gamma",      "genspark",   "gitee-ai",         "github-copilot", "github",       "glama",          "gpustack", "grok",     "higress",     "huggingface",  "hyperbolic", "ideogram",  "ima",        "inceptionlabs", "infini",
    "inflection",   "intel",      "internlm",      "jimeng",      "kling",      "kwaipilot",  "lambda",     "lanyun",           "lepton",         "lingxi",       "liquid",         "litellm",  "lmstudio", "longcat",     "lovable",      "macos",      "mcp",       "mcpso",      "meta",          "metaso",
    "miaoda",       "mineru",     "minimax-agent", "minimax",     "mixedbread", "modelscope", "monica",     "n8n",              "nami-ai",        "napkin",       "netease-youdao", "newapi",   "nomic",    "notebooklm",  "nousresearch", "nvidia",     "ocoolai",   "omlx",       "openclaw",      "paddleocr",
    "parallel",     "perplexity", "ph8",           "poe",         "ppio",       "pulse",      "qiniu",      "querit",           "qwencloud",      "radeon-cloud", "rapid-mlx",      "recraft",  "relace",   "riverflow",   "runway",       "searxng",    "sensetime", "serpkite",   "serply",        "skywork",
    "smithery",     "sophnet",    "stability",     "step",        "streamlake", "suno",       "tavily",     "tencent-cloud-ti", "tesseract-js",   "think-any",    "tingwu",         "tng",      "together", "tokendance",  "twitter",      "upstage",    "vercel",    "vertexai",   "vidu",          "volcengine",
    "voyage",       "wenxin",     "workers-ai",    "xiaoyi",      "xinghuo",    "xirang",     "you",        "yuanbao",          "z-ai",           "zero-one",     "zhida",          "zhipu",
};

const choice_table = blk: {
    @setEvalBranchQuota(100000);
    var out: [names.len]Choice = undefined;
    for (names, 0..) |id, i| out[i] = .{ .id = id, .label = label(id) };
    break :blk out;
};
pub const choices: []const Choice = &choice_table;

fn label(id: []const u8) []const u8 {
    if (std.mem.eql(u8, id, "302ai")) return "302.AI";
    if (std.mem.eql(u8, id, "abacus")) return "Abacus.AI";
    if (std.mem.eql(u8, id, "aihubmix")) return "AiHubMix";
    if (std.mem.eql(u8, id, "azureai")) return "Azure AI";
    if (std.mem.eql(u8, id, "baidu")) return "百度 Baidu";
    if (std.mem.eql(u8, id, "cloudflare")) return "Cloudflare";
    if (std.mem.eql(u8, id, "deepseek")) return "DeepSeek";
    if (std.mem.eql(u8, id, "google")) return "Google";
    if (std.mem.eql(u8, id, "groq")) return "Groq";
    if (std.mem.eql(u8, id, "mistral")) return "Mistral";
    if (std.mem.eql(u8, id, "ollama")) return "Ollama";
    if (std.mem.eql(u8, id, "openai")) return "OpenAI";
    if (std.mem.eql(u8, id, "openrouter")) return "OpenRouter";
    if (std.mem.eql(u8, id, "qwen")) return "通义千问 Qwen";
    if (std.mem.eql(u8, id, "silicon")) return "硅基流动 SiliconFlow";
    if (std.mem.eql(u8, id, "fireworks")) return "Fireworks AI";
    if (std.mem.eql(u8, id, "moonshot")) return "月之暗面 Moonshot";
    if (std.mem.eql(u8, id, "jina")) return "Jina AI";
    return id;
}

const Slot = struct { hash: u64 = 0, image: ?ui.Image = null };
pub const Cache = struct {
    slots: [max_cached]Slot = @splat(.{}),
    len: usize = 0,
    allocator: ?Allocator = null,

    pub fn deinit(self: *Cache, a: Allocator) void {
        const owner = self.allocator orelse a;
        for (self.slots[0..self.len]) |slot| if (slot.image) |bitmap| owner.free(bitmap.pixels);
        self.* = .{};
    }

    fn image(self: *Cache, c: *ui.Context, hash: u64, bytes: []const u8) ?ui.Image {
        for (self.slots[0..self.len]) |slot| if (slot.hash == hash) return slot.image;
        if (self.allocator == null) self.allocator = c.gpa;
        if (self.len == max_cached) return null;
        const pixmap = ui.png.decode(self.allocator.?, bytes) catch return null;
        const result = ui.Image{ .w = pixmap.w, .h = pixmap.h, .pixels = pixmap.data };
        self.slots[self.len] = .{ .hash = hash, .image = result };
        self.len += 1;
        return result;
    }
};

pub fn draw(cache: *Cache, c: *ui.Context, name: []const u8, avatar: ?[]const u8, size: f32) void {
    const box = ui.div(c).size(size, size).center().rounded(size / 2).clip();
    defer box.end();
    if (avatar) |value| if (asset(cache, c, value)) |image| {
        _ = ui.image(c, image, null, .{ .width = .fill, .height = .fill }) catch {};
        return;
    };
    _ = box.bg(c.theme.accent.withAlpha(0.15));
    const text = std.mem.trim(u8, name, " \t\r\n");
    const len = if (text.len == 0) 0 else std.unicode.utf8ByteSequenceLength(text[0]) catch 1;
    ui.text(c, if (len == 0) "P" else text[0..@min(len, text.len)], .{ .size = @max(12, size / 3), .weight = .medium });
}

fn asset(cache: *Cache, c: *ui.Context, value: []const u8) ?ui.Image {
    const hash = std.hash.Wyhash.hash(0, value);
    for (cache.slots[0..cache.len]) |slot| if (slot.hash == hash) return slot.image;
    if (std.mem.startsWith(u8, value, "png:")) {
        const encoded = value[4..];
        if (encoded.len > std.base64.standard.Encoder.calcSize(max_avatar_bytes)) return null;
        const len = std.base64.standard.Decoder.calcSizeForSlice(encoded) catch return null;
        if (len == 0 or len > max_avatar_bytes) return null;
        const bytes = c.gpa.alloc(u8, len) catch return null;
        defer c.gpa.free(bytes);
        std.base64.standard.Decoder.decode(bytes, encoded) catch return null;
        return cache.image(c, hash, bytes);
    }
    for (names) |id| if (std.mem.eql(u8, id, value)) return cache.image(c, hash, logo(id));
    return null;
}

fn logo(id: []const u8) []const u8 {
    inline for (names) |name| if (std.mem.eql(u8, id, name)) return @embedFile("provider_logos/" ++ name ++ ".png");
    return &.{};
}
