//! Persisted wire protocols for model discovery and managed launches.
pub const Protocol = enum {
    openai_chat,
    openai_responses,
    anthropic_messages,
};
