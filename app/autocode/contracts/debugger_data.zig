//! Debugger settings in reference page order.
const E = @import("editor_settings.zig");
const group = E.groups.len + E.language_tools.groups.len + E.search_files.groups.len + E.window_layout.groups.len + E.panels.groups.len;

pub const SteppingGranularity = enum { line, statement, instruction };
pub const ids = [_][:0]const u8{
    "debugger_stepping_granularity",
    "debugger_save_breakpoints",
    "debugger_timeout",
    "debugger_log_dap_communications",
    "debugger_format_dap_log_messages",
};

pub const fields = [_]E.Field{
    field("stepping_granularity", .{ .choice = &.{
        .{ .json = @tagName(SteppingGranularity.line), .title = title("Line", "行") },
        .{ .json = @tagName(SteppingGranularity.statement), .title = title("Statement", "语句") },
        .{ .json = @tagName(SteppingGranularity.instruction), .title = title("Instruction", "指令") },
    } }, .{ .choice = @backingInt(SteppingGranularity.line) }, title("Stepping Granularity", "单步粒度"), title("Choose the step size when the debug adapter supports it.", "在调试适配器支持时选择单步执行的粒度。")),
    field("save_breakpoints", .toggle, .{ .flag = true }, title("Save Breakpoints", "保存断点"), title("Reuse breakpoints across workspace sessions.", "在工作区的不同会话之间复用断点。")),
    field("timeout", .{ .number = .{ .min = 0, .max = 60000, .step = 100, .integer = true } }, .{ .number = 2000 }, title("Timeout", "超时"), title("TCP adapter connection timeout in milliseconds.", "TCP 调试适配器的连接超时（毫秒）。")),
    field("log_dap_communications", .toggle, .{ .flag = true }, title("Log DAP Communications", "记录 DAP 通信"), title("Keep a bounded log of DAP metadata per window. No message payloads or private data are recorded.", "每个窗口保留大小受限的 DAP 元数据日志，不记录消息载荷或私密数据。")),
    field("format_dap_log_messages", .toggle, .{ .flag = true }, title("Format DAP Log Messages", "格式化 DAP 日志消息"), title("Use a readable format for DAP log metadata.", "以易读的格式显示 DAP 日志元数据。")),
};

pub fn inGroup(f: *const E.Field) bool {
    return f.group == group;
}

fn title(en: []const u8, zh: []const u8) E.Title {
    return .{ .en = en, .zh = zh };
}

fn field(comptime name: []const u8, kind: E.Kind, default: E.Value, label: E.Title, detail: E.Title) E.Field {
    return .{ .group = group, .path = "debugger." ++ name, .scope = .global, .kind = kind, .default = default, .title = label, .detail = detail };
}
