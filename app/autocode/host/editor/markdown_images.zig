//! One worker per window. Only the UI thread mutates the cache and publishes image views.
const std = @import("std");
const ui = @import("zigui_ui");
const svg = @import("zigui_svg");
const project = @import("autocode_project");
const Workbench = @import("../../workbench.zig").Workbench;
const trust = @import("../workspace/workspace_trust.zig");
const paths = @import("markdown_paths.zig");
const wic = @import("../../platform/windows/images/decode.zig");
const Allocator = std.mem.Allocator;
const max_pixels = 12 << 20;
const max_entries = 64;

extern "kernel32" fn GetDriveTypeW([*:0]const u16) callconv(.winapi) u32;

fn localDrive(root: []const u8) bool {
    const local = @import("../../lsp/protocol/uri.zig").localPath(root) orelse return false;
    const drive: [3:0]u16 = .{ local[0], ':', '\\' };
    return switch (GetDriveTypeW(&drive)) {
        2, 3, 6 => true, // removable, fixed or RAM disk; never a network share
        else => false,
    };
}

const Job = struct {
    gpa: Allocator,
    io: std.Io,
    waker: @import("zigui_base").Waker,
    root: []u8,
    inode: std.Io.File.INode,
    path: []u8,
    policy: ?project.ScanPolicy.Owned,
    done: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    result: ?ui.Pixmap = null,
    // UI thread only. Invalidating a running job never frees its inputs prematurely.
    discard: bool = false,

    fn start(app: *Workbench, root: []const u8, path: []const u8) !*Job {
        const a = app.allocator;
        const job = try a.create(Job);
        errdefer a.destroy(job);
        const dir = try a.dupe(u8, root);
        errdefer a.free(dir);
        const name = try a.dupe(u8, path);
        errdefer a.free(name);
        const policy: project.ScanPolicy = .{
            .protected = app.config.general.private_files,
            .exclusions = app.config.editor.get(.file_scan_exclusions, null).?.names,
        };
        job.* = .{
            .gpa = a,
            .io = app.io,
            .waker = app.window.waker(),
            .root = dir,
            .path = name,
            .inode = app.workspace_trust.inode,
            .policy = try policy.clone(a),
        };
        errdefer job.policy.?.deinit();
        job.thread = try std.Thread.spawn(.{}, run, .{job});
        return job;
    }

    fn run(job: *Job) void {
        job.result = job.load() catch null;
        job.done.store(true, .release);
        job.waker.wake();
    }

    fn load(job: *Job) !ui.Pixmap {
        var model = try project.Model.init(job.gpa, job.io, job.root, .{});
        defer model.deinit();
        if (model.resolver.root_inode != job.inode or !std.mem.eql(u8, model.root_path, job.root))
            return error.WorkspaceChanged;
        model.adoptPolicy(job.policy.?);
        job.policy = null;
        const vector = std.ascii.eqlIgnoreCase(std.Io.Dir.path.extension(job.path), ".svg");
        const limit = if (vector) @as(usize, svg.max_source_bytes) else 8 << 20;
        const file = try model.readCheckedPreview(job.path, limit, false);
        defer job.gpa.free(file.bytes);
        if (file.linked) return error.LinkedResource;
        if (!vector) return wic.decodeDocument(job.gpa, file.bytes);
        const image = try svg.renderFitted(job.gpa, file.bytes, svg.Color.black);
        return .{ .w = image.w, .h = image.h, .data = image.pixels };
    }
};

const Entry = struct {
    path: []u8,
    pixels: ?ui.Pixmap,
    used: u64,
};

pub const Cache = struct {
    entries: std.ArrayList(Entry) = .empty,
    pixels: usize = 0,
    frame: u64 = 0,
    job: ?*Job = null,
    request: [paths.capacity]u8 = undefined,
    len: usize = 0,
    dirty: bool = false,
    enabled: bool = false,

    /// No disk access in the view. Queue at most one new path until the next frame.
    pub fn lookup(self: *Cache, base: ?[]const u8, url: []const u8) ?ui.Image {
        if (!self.enabled) return null;
        var storage: [paths.capacity]u8 = undefined;
        const path = paths.resolve(&storage, base, url) orelse return null;
        const ext = std.Io.Dir.path.extension(path);
        for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".svg" }) |kind| {
            if (std.ascii.eqlIgnoreCase(kind, ext)) break;
        } else return null;
        for (self.entries.items) |*entry| {
            if (!std.mem.eql(u8, entry.path, path)) continue;
            entry.used = self.frame;
            const pm = entry.pixels orelse return null;
            return .{ .w = pm.w, .h = pm.h, .pixels = pm.data };
        }
        if (self.job == null and self.len == 0) {
            @memcpy(self.request[0..path.len], path);
            self.len = path.len;
        }
        return null;
    }

    pub fn afterFrame(self: *Cache, app: *Workbench) void {
        if (self.len == 0 or self.job != null) return;
        if (self.entries.items.len == max_entries) {
            for (self.entries.items) |entry| {
                if (entry.used != self.frame) break;
            } else return;
        }
        const root = trust.executionRoot(app) orelse return;
        if (!localDrive(root) or !trust.validateExecutionRoot(app)) return;
        self.job = Job.start(app, root, self.request[0..self.len]) catch return;
    }

    pub fn reset(self: *Cache) void {
        if (self.job) |job| job.discard = true;
        self.dirty = true;
        self.len = 0;
        self.enabled = false;
    }

    pub fn beforeFrame(self: *Cache, app: *Workbench) void {
        self.frame +%= 1;
        self.len = 0;
        if (trust.executionRoot(app) == null) self.reset();
        if (self.dirty) self.clear(app.allocator);
        self.enabled = trust.executionRoot(app) != null;
        if (self.job) |job| {
            if (!job.done.load(.acquire)) return;
            if (!job.discard and !trust.validateExecutionRoot(app)) job.discard = true;
            self.join(job);
        }
    }

    pub fn stop(self: *Cache) void {
        if (self.job) |job| {
            job.discard = true;
            self.join(job);
        }
    }

    pub fn deinit(self: *Cache, a: Allocator) void {
        self.stop();
        self.clear(a);
        self.entries.deinit(a);
    }

    fn join(self: *Cache, job: *Job) void {
        job.thread.join();
        self.job = null;
        const a = job.gpa;
        defer a.destroy(job);
        defer a.free(job.root);
        defer if (job.policy) |*policy| policy.deinit();
        if (!job.discard and self.store(a, job.path, job.result)) return;
        if (job.result) |*pm| pm.deinit(a);
        // A full pixel budget is a negative result, not a request to decode again.
        if (!job.discard and self.store(a, job.path, null)) return;
        a.free(job.path);
    }

    // Never evict images requested in the previous frame: otherwise a long document
    // would trigger an endless loop of decoding and evicting its own images.
    fn store(self: *Cache, a: Allocator, path: []u8, pixels: ?ui.Pixmap) bool {
        const count = if (pixels) |pm| pm.data.len else 0;
        while (self.entries.items.len >= max_entries or self.pixels + count > max_pixels) {
            var oldest: ?usize = null;
            for (self.entries.items, 0..) |entry, i| {
                if (entry.used +| 1 >= self.frame) continue;
                if (oldest == null or self.entries.items[oldest.?].used > entry.used) oldest = i;
            }
            self.remove(a, oldest orelse return false);
        }
        self.entries.append(a, .{ .path = path, .pixels = pixels, .used = self.frame }) catch
            return false;
        self.pixels += count;
        return true;
    }

    fn remove(self: *Cache, a: Allocator, index: usize) void {
        var old = self.entries.swapRemove(index);
        a.free(old.path);
        if (old.pixels) |*pm| {
            self.pixels -= pm.data.len;
            pm.deinit(a);
        }
    }

    fn clear(self: *Cache, a: Allocator) void {
        while (self.entries.items.len > 0) self.remove(a, self.entries.items.len - 1);
        self.dirty = false;
    }
};
