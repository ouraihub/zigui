//! Model ID conventions shared by the catalog and the model views.
const std = @import("std");

/// Tag names are persisted in the model catalog.
pub const Purpose = enum { chat, image, video, tts, stt, embedding, rerank, unknown };

/// Mirrors the rule order in zig-kit/src/ai/model_type.zig.
pub fn infer(id: []const u8) Purpose {
    const rules = [_]struct { words: []const []const u8, purpose: Purpose }{
        .{ .words = &.{"embed"}, .purpose = .embedding },
        .{ .words = &.{"rerank"}, .purpose = .rerank },
        .{ .words = &.{ "tts", "speech" }, .purpose = .tts },
        .{ .words = &.{ "whisper", "stt", "transcri" }, .purpose = .stt },
        .{ .words = &.{ "dall-e", "image", "flux", "imagen" }, .purpose = .image },
        .{ .words = &.{ "video", "sora", "veo" }, .purpose = .video },
    };
    for (rules) |rule| {
        for (rule.words) |word| if (std.ascii.findIgnoreCase(id, word) != null) return rule.purpose;
    }
    return .chat;
}

/// The ID up to its first `-`, `/` or `:`. The view localizes the empty group.
pub fn group(id: []const u8) []const u8 {
    return id[0 .. std.mem.findAny(u8, id, "-/:") orelse id.len];
}
