//! Results handed off by the background project worker.
const project = @import("root.zig");
const git = @import("git.zig");
const Allocator = @import("std").mem.Allocator;
const contract = @import("autocode_project_contract");

pub const Preview = union(enum) {
    bytes: []u8,
    binary: []u8,
    failure: project.Error,
};

pub const History = struct {
    generation: u64,
    graph: ?contract.GitHistory = null,
    blame: ?contract.GitBlame = null,

    pub fn deinit(self: *History) void {
        if (self.graph) |*graph| graph.deinit();
        if (self.blame) |*blame| blame.deinit();
    }
};

/// Results transfer ownership to the UI in `take`.
pub const Update = struct {
    tree: ?project.Error!project.Snapshot = null,
    finder: ?project.Error!project.Snapshot = null,
    preview: ?Preview = null,
    preview_linked: bool = false,
    generation: u64 = 0,
    git: ?git.Error![]git.Mark = null,
    git_generation: u64 = 0,
    branch: ?git.Branch = null,
    git_panel: ?contract.GitPanelResult = null,
    git_panel_generation: u64 = 0,
    history: ?History = null,
    commit_files: ?@import("worker_commit_files.zig").Result = null,
    search: ?project.Error!project.SearchResult = null,
    search_generation: u64 = 0,
    watch_failed: bool = false,

    pub fn deinit(self: *Update, allocator: Allocator) void {
        clearSnapshot(self.tree);
        clearSnapshot(self.finder);
        if (self.preview) |p| switch (p) {
            .bytes, .binary => |bytes| allocator.free(bytes),
            .failure => {},
        };
        if (self.git) |result| if (result) |marks| allocator.free(marks) else |_| {};
        self.clearSearch();
        self.clearGitPanel();
        self.clearHistory();
        self.clearCommitFiles();
        self.* = .{};
    }

    pub fn clearSnapshot(slot: ?project.Error!project.Snapshot) void {
        if (slot) |result| if (result) |snapshot| {
            var owned = snapshot;
            owned.deinit();
        } else |_| {};
    }

    pub fn clearGitPanel(self: *Update) void {
        if (self.git_panel) |*result| result.deinit();
        self.git_panel = null;
        self.git_panel_generation = 0;
    }

    pub fn clearHistory(self: *Update) void {
        if (self.history) |*result| result.deinit();
        self.history = null;
    }

    pub fn clearCommitFiles(self: *Update) void {
        if (self.commit_files) |*result| result.deinit();
        self.commit_files = null;
    }

    pub fn clearSearch(self: *Update) void {
        if (self.search) |result| {
            if (result) |value| {
                var owned = value;
                owned.deinit();
            } else |_| {}
            self.search = null;
            self.search_generation = 0;
        }
    }
};
