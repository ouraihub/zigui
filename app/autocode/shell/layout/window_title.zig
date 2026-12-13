//! Window title expansion for the local workbench.
const std = @import("std");
const Shell = @import("../root.zig").Shell;
const default = "${projectName}${separator}${fileName}";
pub fn render(s: *const Shell, buf: []u8) []const u8 {
    const prefs = &s.workspace.editor_settings;
    const template = prefs.get(.window_title_format, null).?.text;
    const separator = prefs.get(.window_title_separator, null).?.text;
    return expand(s, buf, template, separator) orelse expand(s, buf, default, separator) orelse "Autocode";
}

fn expand(s: *const Shell, buf: []u8, template: []const u8, separator: []const u8) ?[]const u8 {
    const path = if (s.active_tab == .workspace and s.workspace_open) s.workspace.selection orelse "" else "";
    const name = std.Io.Dir.path.basename(path);
    var full_buf: [4096]u8 = undefined;
    const full = if (path.len != 0 and s.absolute_root != null) std.fmt.bufPrint(&full_buf, "{s}\\{s}", .{ s.absolute_root.?, path }) catch path else path;
    const variables = .{
        .projectName = s.project_name orelse "",
        .fileName = name,
        .filePath = full,
        .relativePath = path,
        .fileStem = std.Io.Dir.path.stem(name),
        .appName = "Autocode",
        .branch = s.git_branch orelse "",
        .remoteName = "",
        .remoteHost = "",
    };
    var writer: std.Io.Writer = .fixed(buf);
    var rest = template;
    var pending_separator = false;
    while (rest.len != 0) {
        const start = std.mem.indexOf(u8, rest, "${") orelse rest.len;
        if (start != 0) {
            append(&writer, rest[0..start], separator, &pending_separator) catch return null;
            rest = rest[start..];
        }
        if (rest.len == 0) break;
        const end = std.mem.indexOfScalar(u8, rest, '}') orelse {
            append(&writer, rest, separator, &pending_separator) catch return null;
            break;
        };
        const key = rest[2..end];
        rest = rest[end + 1 ..];
        if (std.mem.eql(u8, key, "separator")) {
            pending_separator = writer.buffered().len != 0;
            continue;
        }
        const value = inline for (@typeInfo(@TypeOf(variables)).@"struct".field_names) |field| {
            if (std.mem.eql(u8, key, field)) break @as([]const u8, @field(variables, field));
        } else "";
        append(&writer, value, separator, &pending_separator) catch return null;
    }
    const result = writer.buffered();
    return if (std.mem.trim(u8, result, " \t").len != 0) result else null;
}

fn append(writer: *std.Io.Writer, value: []const u8, separator: []const u8, pending: *bool) !void {
    if (value.len == 0) return;
    if (pending.*) try writer.writeAll(separator);
    pending.* = false;
    try writer.writeAll(value);
}

test "window title joins only nonempty template segments" {
    var s: Shell = .{ .project_name = "project", .active_tab = .workspace };
    s.workspace.selection = "src/main.zig";
    var buf: [80]u8 = undefined;
    const template = "${projectName}${separator}${remoteHost}${separator}${fileStem}";
    try std.testing.expectEqualStrings("project / main", expand(&s, &buf, template, " / ").?);
    s.workspace_open = false;
    try std.testing.expectEqualStrings("project", expand(&s, &buf, template, " / ").?);
}
