//! Labels shared by the session list and active conversation.
const events = @import("autocode_agent_events");
const Backend = events.Backend;
const Locale = @import("autocode_i18n").Locale;

pub fn backendLabel(locale: Locale, backend: Backend) []const u8 {
    return switch (backend) {
        .pi => "Pi",
        .omp => "OMP",
        .dsh => "DSH",
        .embedded => if (locale == .zh_cn) "内嵌引擎" else "Embedded",
    };
}

const Labels = struct {
    conversation: []const u8,
    conversations: []const u8,
    search: []const u8,
    no_matches: []const u8,
    empty: []const u8,
    composer: []const u8,
    send: []const u8,
    local_only: []const u8,
    author: []const u8,
};

pub fn labels(locale: Locale) Labels {
    return if (locale == .zh_cn) .{
        .conversation = "新对话",
        .conversations = "对话",
        .search = "搜索会话…",
        .no_matches = "没有匹配的会话。",
        .empty = "暂无消息",
        .composer = "输入消息…",
        .send = "添加消息",
        .local_only = "未连接模型 · 消息仅保留在本次运行中",
        .author = "你",
    } else .{
        .conversation = "New conversation",
        .conversations = "Conversations",
        .search = "Search conversations…",
        .no_matches = "No matching conversations.",
        .empty = "No messages yet",
        .composer = "Write a message…",
        .send = "Add message",
        .local_only = "No model connected · messages are kept until exit",
        .author = "You",
    };
}

pub fn outcomeMessage(outcome: events.Outcome) @import("autocode_i18n").Message {
    return switch (outcome) {
        .completed => .agent_completed,
        .canceled => .agent_canceled,
        .failed => .agent_failed,
        .timed_out => .agent_timed_out,
    };
}
