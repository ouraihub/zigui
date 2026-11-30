//! Headless Windows child processes and portable stdio framing.

/// Owns a Windows process, its three anonymous pipes, and its process tree's Job Object.
pub const Child = @import("platform/windows/Child.zig");

/// Mutable Windows CRT command-line encoding for native process launchers.
pub const windows_command_line = @import("platform/windows/command_line.zig");

const jsonl = @import("jsonl.zig");
/// Reads bounded JSON Lines frames from a buffered I/O reader.
pub const JsonlReader = jsonl.JsonlReader;
/// Writes a compact JSON value followed by LF.
pub const writeJsonl = jsonl.writeJsonl;

const stdio = @import("stdio.zig");
/// Reads bounded Content-Length frames from a buffered I/O reader.
pub const StdioReader = stdio.StdioReader;
/// Writes a Content-Length header and a byte payload.
pub const writeStdio = stdio.writeStdio;
