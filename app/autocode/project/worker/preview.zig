//! Worker-thread preview and Git marker reads. A selection owns its path, never UI buffers.
const std = @import("std");
const project = @import("../root.zig");
const git = @import("../git/repository.zig");
const git_markers = @import("../git/markers.zig");
const Update = @import("update.zig").Update;
const max_image_bytes = 16 * 1024 * 1024;

fn imagePath(path: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.Io.Dir.path.extension(path), ".png");
}

/// Owns the copied relative path until transferred into a selection.
pub const Request = struct { path: []u8, generation: u64 };

/// A deferred marker read is bound to the latest unlinked text preview by digest.
pub const Selection = struct {
    root: []const u8,
    canceled: *const std.atomic.Value(bool),
    current: ?Request = null,
    marker_version: ?project.editor_file.Digest = null,

    /// Release the selected path after the last scan callback returns.
    pub fn deinit(self: *Selection, allocator: std.mem.Allocator) void {
        if (self.current) |item| allocator.free(item.path);
        self.* = undefined;
    }

    /// Borrow the selected path until replacement or shutdown.
    pub fn path(self: *const Selection) ?[]const u8 {
        return if (self.current) |item| item.path else null;
    }

    /// Identify selection changes across a tree or finder scan.
    pub fn generation(self: *const Selection) ?u64 {
        return if (self.current) |item| item.generation else null;
    }

    /// Consume the request and return the owned preview update to the worker.
    pub fn select(
        self: *Selection,
        model: *project.Model,
        item: Request,
        defer_markers: bool,
    ) Update {
        if (self.current) |old| model.allocator.free(old.path);
        self.current = item;
        return self.refresh(model, defer_markers).?;
    }

    /// Re-read the selection after a watcher wake or a policy change.
    pub fn refresh(self: *Selection, model: *project.Model, defer_markers: bool) ?Update {
        const item = self.current orelse return null;
        var update = readPreview(model, item);
        const policy = model.scanPolicy();
        const has_markers = update.preview.? == .bytes and !update.preview_linked and
            policy.git_enabled and (policy.git_diff or policy.git_status);
        self.marker_version = null;
        if (has_markers and defer_markers) {
            self.marker_version = project.editor_file.digest(update.preview.?.bytes);
        } else {
            update.git = if (has_markers)
                self.markers(model, item.path, update.preview.?.bytes)
            else
                error.Unsupported;
            update.git_generation = item.generation;
        }
        return update;
    }

    /// Consume a deferred marker version before checking the request queue.
    pub fn takeVersion(self: *Selection) ?project.editor_file.Digest {
        const version = self.marker_version;
        self.marker_version = null;
        return version;
    }

    /// Return markers only if the file is unchanged and still not linked.
    pub fn deferredMarkers(
        self: *Selection,
        model: *project.Model,
        version: project.editor_file.Digest,
    ) ?Update {
        const item = self.current.?;
        // Re-read rather than retain an extra copy of the published document.
        // A watcher refresh handles changes made while the tree was scanning.
        const limit = project.editor_file.max_bytes;
        const preview = model.readCheckedPreview(item.path, limit, true) catch return null;
        defer model.allocator.free(preview.bytes);
        if (preview.linked) return null;
        if (!std.mem.eql(u8, &version, &project.editor_file.digest(preview.bytes))) return null;
        return .{
            .git = self.markers(model, item.path, preview.bytes),
            .git_generation = item.generation,
            .git_version = version,
        };
    }

    fn markers(
        self: *Selection,
        model: *project.Model,
        relative: []const u8,
        bytes: []const u8,
    ) git.Error![]git.Mark {
        const policy = model.scanPolicy();
        if (!policy.git_enabled) return error.Unsupported;
        if (policy.git_diff) {
            return git_markers.read(model, relative, bytes, self.canceled) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Unsupported,
            };
        }
        if (policy.git_status)
            return git.marks(model.allocator, model.io, self.root, relative, bytes);
        return error.Unsupported;
    }

    fn readPreview(model: *project.Model, item: Request) Update {
        const image = imagePath(item.path);
        const limit: usize = if (image) max_image_bytes else project.editor_file.max_bytes;
        const preview = model.readCheckedPreview(item.path, limit, !image) catch |err|
            return .{ .preview = .{ .failure = err }, .generation = item.generation };
        return .{
            .preview = if (image) .{ .binary = preview.bytes } else .{ .bytes = preview.bytes },
            .generation = item.generation,
            .preview_linked = preview.linked,
        };
    }
};
