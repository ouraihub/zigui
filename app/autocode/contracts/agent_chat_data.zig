//! Agent Chat preferences in reference page order.
const E = @import("editor_settings.zig");
const base = E.groups.len + E.language_tools.groups.len + E.search_files.groups.len + E.window_layout.groups.len + E.panels.groups.len + E.version_control.groups.len;

pub const Group = enum { general, chat, new_chats, agents, context, commit_messages, notifications };
pub const Dock = enum { left, right };
pub const SendWith = enum { enter, modifier_enter };
pub const ModelPicker = enum { full, compact };
pub const DefaultEffort = enum { last_used, off, minimal, low, medium, high, xhigh, max };
pub const Permission = enum { ask, deny };
pub const CommitMessageAgent = enum { automatic, claude_code, codex, opencode, pi, omp, dsh };

pub const groups = [_]E.Title{
    title("General", "常规"),
    title("Chat", "对话"),
    title("New Chats", "新对话"),
    title("Agents", "智能体"),
    title("Context", "上下文"),
    title("Commit Messages", "提交消息"),
    title("Notifications", "通知"),
};

pub const ids = [_][:0]const u8{
    "agent_chat_enabled",                   "agent_chat_dock",                        "agent_chat_chat_panel_dock",
    "agent_chat_send_with",                 "agent_chat_while_working",               "agent_chat_compact_transcript",
    "agent_chat_model_picker",              "agent_chat_dictation",                   "agent_chat_confirm_quit_while_working",
    "agent_chat_prevent_idle_sleep",        "agent_chat_default_effort",              "agent_chat_claude_code_permission",
    "agent_chat_codex_permission",          "agent_chat_opencode_permission",         "agent_chat_pi_permission",
    "agent_chat_omp_permission",            "agent_chat_dsh_permission",              "agent_chat_claude_in_chrome",
    "agent_chat_claude_code",               "agent_chat_codex",                       "agent_chat_opencode",
    "agent_chat_pi",                        "agent_chat_omp",                         "agent_chat_dsh",
    "agent_chat_auto_compact",              "agent_chat_auto_compact_limit",          "agent_chat_commit_message_agent",
    "agent_chat_commit_message_model",      "agent_chat_commit_message_instructions", "agent_chat_sound_when_done",
    "agent_chat_sound_when_needs_input",    "agent_chat_sound_on_error",              "agent_chat_notifications",
    "agent_chat_notify_only_in_background",
};

pub const available = [_]E.Id{
    .agent_chat_enabled,                    .agent_chat_dock,            .agent_chat_send_with,              .agent_chat_compact_transcript,
    .agent_chat_model_picker,               .agent_chat_default_effort,  .agent_chat_pi,                     .agent_chat_omp,
    .agent_chat_dsh,                        .agent_chat_pi_permission,   .agent_chat_omp_permission,         .agent_chat_dsh_permission,
    .agent_chat_prevent_idle_sleep,         .agent_chat_sound_when_done, .agent_chat_sound_when_needs_input, .agent_chat_sound_on_error,
    .agent_chat_confirm_quit_while_working,  .agent_chat_dictation,
};

const docks = [_]E.Choice{ option("left", "Left", "左侧"), option("right", "Right", "右侧") };
const permissions = [_]E.Choice{ option("ask", "Ask", "询问"), option("deny", "Deny", "拒绝") };
const permissions_detail = title("Ask before approving permission requests, or automatically deny them. This does not grant any permissions.", "收到权限请求时询问，或自动拒绝。此设置不会授予任何权限。");
const rust_permissions_detail = title("Starting permission mode for new chats with this agent.", "此智能体新对话的初始权限模式。");
const visibility_detail = title("Show this engine in the new chat menu. Local Chat remains available.", "在新对话菜单中显示此引擎。本地对话始终可用。");
const rust_visibility_detail = title("Show this engine in the new chat and saved chat menus.", "在新对话和已保存对话菜单中显示此引擎。");

pub const fields = [_]E.Field{
    toggle(.general, "enabled", true, title("Enable Agent Chat", "启用智能体对话"), title("Show the agent panel and its commands. Turning this off stops running agents without deleting chats.", "显示智能体面板及其命令。关闭后会停止正在运行的智能体，但不会删除对话。")),
    choice(.general, "dock", &docks, 0, title("Agent Panel Dock", "智能体面板停靠位置"), title("Where to dock the agent panel.", "选择智能体面板的停靠位置。")),
    choice(.general, "chat_panel_dock", &docks, 1, title("Chat Panel Dock", "对话面板停靠位置"), title("Where to dock a chat moved out of its tab.", "选择从标签页移出的对话的停靠位置。")),
    choice(.chat, "send_with", &.{ option("enter", "Enter", "Enter"), option("modifier_enter", "Ctrl+Enter", "Ctrl+Enter") }, 0, title("Send With", "发送方式"), title("Which key sends a message from the chat box.", "在对话输入框中用哪个键发送消息。")),
    choice(.chat, "while_working", &.{ option("queue", "Queue", "排队"), option("steer", "Steer", "引导") }, 0, title("While Working", "工作时发送"), title("Queue new messages until the agent finishes or send them immediately.", "等待智能体完成后发送消息，或立即发送。")),
    toggle(.chat, "compact_transcript", false, title("Compact Transcript", "精简对话记录"), title("Fold intermediate activity so the reply stands out.", "折叠中间活动，突出显示回复。")),
    choice(.chat, "model_picker", &.{ option("full", "Full", "完整"), option("compact", "Compact", "紧凑") }, 0, title("Model Picker", "模型选择器"), title("The layout of the model and effort picker.", "模型和推理强度选择器的布局。")),
    toggle(.chat, "dictation", true, title("Dictation", "听写"), title("Show the Windows voice typing button. Windows normally uses online speech recognition.", "显示 Windows 语音输入按钮。Windows 听写通常使用在线语音识别。")),
    toggle(.chat, "confirm_quit_while_working", true, title("Ask Before Quitting", "退出前询问"), title("Ask before quitting or restarting while an agent is working.", "智能体工作时，在退出或重启前询问。")),
    toggle(.chat, "prevent_idle_sleep", true, title("Keep Computer Awake", "保持电脑唤醒"), title("Prevent idle sleep while an agent is working.", "智能体工作时阻止电脑自动休眠。")),
    choice(.new_chats, "default_effort", &.{ option("last_used", "Last Used", "上次使用"), option("off", "Off", "关闭"), option("minimal", "Minimal", "极低"), option("low", "Low", "低"), option("medium", "Medium", "中"), option("high", "High", "高"), option("xhigh", "X-High", "超高"), option("max", "Max", "最高") }, 0, title("Default Effort", "默认推理强度"), title("Starting effort for new OMP chats with supported models. Last Used keeps the previous effort.", "适用于支持该设置的 OMP 模型的新对话；「上次使用」沿用之前的强度。")),
    choice(.new_chats, "default_permission.claude_code", &.{ option("ask", "Ask", "询问"), option("accept_edits", "Accept Edits", "接受编辑"), option("auto", "Auto", "自动"), option("dont_ask", "Don't Ask", "不询问"), option("bypass", "Bypass", "跳过") }, 2, title("Claude Code Permission", "Claude Code 权限"), rust_permissions_detail),
    choice(.new_chats, "default_permission.codex", &.{ option("read_only", "Read Only", "只读"), option("auto", "Auto", "自动"), option("approve_for_me", "Approve for Me", "代为批准"), option("full_access", "Full Access", "完全访问") }, 1, title("Codex Permission", "Codex 权限"), rust_permissions_detail),
    choice(.new_chats, "default_permission.opencode", &.{ option("ask", "Ask", "询问"), option("accept_edits", "Accept Edits", "接受编辑"), option("auto", "Auto", "自动"), option("full_access", "Full Access", "完全访问") }, 2, title("OpenCode Permission", "OpenCode 权限"), rust_permissions_detail),
    choice(.new_chats, "default_permission.pi", &permissions, 0, title("Pi Permission", "Pi 权限"), permissions_detail),
    choice(.new_chats, "default_permission.omp", &permissions, 0, title("OMP Permission", "OMP 权限"), permissions_detail),
    choice(.new_chats, "default_permission.dsh", &permissions, 0, title("DSH Permission", "DSH 权限"), permissions_detail),
    toggle(.agents, "claude_in_chrome", true, title("Claude in Chrome", "Claude in Chrome"), title("Let Claude Code use the Claude in Chrome extension.", "允许 Claude Code 使用 Claude in Chrome 扩展。")),
    toggle(.agents, "agents.claude_code", true, title("Claude Code", "Claude Code"), rust_visibility_detail),
    toggle(.agents, "agents.codex", true, title("Codex", "Codex"), rust_visibility_detail),
    toggle(.agents, "agents.opencode", true, title("OpenCode", "OpenCode"), rust_visibility_detail),
    toggle(.agents, "agents.pi", true, title("Pi", "Pi"), visibility_detail),
    toggle(.agents, "agents.omp", true, title("OMP", "OMP"), visibility_detail),
    toggle(.agents, "agents.dsh", true, title("DSH", "DSH"), visibility_detail),
    toggle(.context, "auto_compact", false, title("Auto-Compact", "自动压缩"), title("Compact the conversation at the context limit for Claude Code and Codex.", "Claude Code 和 Codex 达到上下文上限时压缩对话。")),
    field(.context, "auto_compact_limit", .{ .number = .{ .min = 100000, .max = 1000000, .step = 10000, .integer = true } }, .{ .number = 200000 }, title("Context Limit", "上下文上限"), title("Token count that triggers compaction (100,000–1,000,000).", "触发压缩的令牌数（100,000–1,000,000）。")),
    choice(.commit_messages, "commit_message.agent", &.{ option("automatic", "Automatic", "自动"), option("claude_code", "Claude Code", "Claude Code"), option("codex", "Codex", "Codex"), option("opencode", "OpenCode", "OpenCode"), option("pi", "Pi", "Pi"), option("omp", "OMP", "OMP"), option("dsh", "DSH", "DSH") }, @backingInt(CommitMessageAgent.automatic), title("Commit Message Agent", "提交消息智能体"), title("Git commit message engine: Automatic (first installed), Claude Code, Codex, OpenCode, Pi, OMP, or DSH.", "Git 提交消息引擎：自动（首个已安装）、Claude Code、Codex、OpenCode、Pi、OMP 或 DSH。")),
    field(.commit_messages, "commit_message.model", .text, null, title("Commit Message Model", "提交消息模型"), title("When unset, use a small, fast model.", "未设置时使用快速的小型模型。")),
    field(.commit_messages, "commit_message.instructions", .text, null, title("Commit Message Instructions", "提交消息指令"), title("Extra instructions for commit messages, such as language or style.", "提交消息的附加指令，例如语言或风格。")),
    toggle(.notifications, "sound_when_done", true, title("Sound When Done", "完成时播放声音"), title("Play a sound when an agent finishes.", "智能体完成时播放声音。")),
    toggle(.notifications, "sound_when_needs_input", true, title("Sound When Input Is Needed", "需要输入时播放声音"), title("Play a sound when an agent needs your input.", "智能体需要输入时播放声音。")),
    toggle(.notifications, "sound_on_error", true, title("Sound On Error", "出错时播放声音"), title("Play a sound when an agent fails.", "智能体出错时播放声音。")),
    toggle(.notifications, "notifications", false, title("Desktop Notifications", "桌面通知"), title("Notify when an agent finishes, needs input, or fails.", "智能体完成、需要输入或出错时显示通知。")),
    toggle(.notifications, "notify_only_in_background", true, title("Only In Background", "仅在后台时通知"), title("Only notify when autocode is not the active app.", "仅当 autocode 不在前台时通知。")),
};

pub fn groupIndex(f: *const E.Field) ?usize {
    return if (f.group >= base and f.group < base + groups.len) f.group - base else null;
}

fn title(en: []const u8, zh: []const u8) E.Title {
    return .{ .en = en, .zh = zh };
}

fn option(comptime json: []const u8, en: []const u8, zh: []const u8) E.Choice {
    return .{ .json = json, .title = title(en, zh) };
}

fn toggle(group: Group, comptime path: []const u8, default: bool, label: E.Title, detail: E.Title) E.Field {
    return field(group, path, .toggle, .{ .flag = default }, label, detail);
}

fn choice(group: Group, comptime path: []const u8, choices: []const E.Choice, default: u8, label: E.Title, detail: E.Title) E.Field {
    return field(group, path, .{ .choice = choices }, .{ .choice = default }, label, detail);
}

fn field(group: Group, comptime path: []const u8, kind: E.Kind, default: ?E.Value, label: E.Title, detail: E.Title) E.Field {
    return .{ .group = base + @backingInt(group), .path = "agent_chat." ++ path, .scope = .global, .kind = kind, .default = default, .title = label, .detail = detail };
}
