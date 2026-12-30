//! Headless engine management and discovery. The desktop owns confirmation and wake targets.
const std = @import("std");
const base = @import("zigui_base");
const packages = @import("zigui_package_install");
const events = @import("autocode_agent_events");
const state = events.install_state;
const Backend = events.Backend;
const catalog = @import("catalog.zig");
const launch = @import("launch.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const Map = std.process.Environ.Map;

const Plan = union(enum) { managed: packages.managed.Plan, global: packages.global.Plan };
const Request = union(enum) { install, prepare, remove: Plan };

pub const Manager = struct {
    gpa: Allocator,
    io: Io,
    dir: Dir,
    env: *const Map,
    /// Inventory is replaced only after a completed operation.
    inventory: std.heap.ArenaAllocator,
    previous: ?std.heap.ArenaAllocator = null,
    rows: [state.external_backends.len]state.Inventory = @splat(.{}),
    job: ?*Job = null,
    prepared: ?*Job = null,

    pub fn init(gpa: Allocator, io: Io, dir: Dir, env: *const Map) Manager {
        var self: Manager = .{ .gpa = gpa, .io = io, .dir = dir, .env = env, .inventory = .init(gpa) };
        self.refresh();
        return self;
    }

    pub fn deinit(self: *Manager) void {
        self.join();
        self.discard();
        self.inventory.deinit();
        if (self.previous) |*old| old.deinit();
    }

    pub fn join(self: *Manager) void {
        if (self.job) |job| {
            job.thread.join();
            job.destroy();
            self.job = null;
        }
    }

    fn refresh(self: *Manager) void {
        if (self.previous) |*old| old.deinit();
        self.previous = self.inventory;
        self.inventory = .init(self.gpa);
        const a = self.inventory.allocator();
        for (state.external_backends, &self.rows) |backend, *row| {
            row.* = .{};
            const command = launch.resolve(a, self.io, self.env, self.dir, backend) catch continue;
            row.* = .{ .path = command.display, .managed = command.managed };
        }
    }

    pub fn discard(self: *Manager) void {
        if (self.prepared) |old| old.destroy();
        self.prepared = null;
    }

    pub fn begin(self: *Manager, backend: Backend, op: state.Operation, waker: base.Waker) !void {
        if (backend == .embedded) return error.UnsupportedBackend;
        if (self.job != null) return error.EngineManagementBusy;
        const prior = self.prepared;
        const request: Request = switch (op) {
            .install => .install,
            .prepare => .prepare,
            .remove => if (prior != null and prior.?.backend == backend)
                .{ .remove = (try prior.?.result).plan }
            else
                return error.InstallationChanged,
        };
        const job = try self.gpa.create(Job);
        job.* = .{ .gpa = self.gpa, .arena = .init(self.gpa), .io = self.io, .dir = self.dir, .env = self.env, .backend = backend, .request = request, .waker = waker };
        errdefer job.destroy();
        // The removal plan borrows from the prepare job. Keep that arena until the removal joins.
        job.thread = try std.Thread.spawn(.{}, Job.run, .{job});
        self.job = job;
    }

    pub const Update = struct { backend: Backend, result: union(enum) { confirm: state.Confirmation, notice: state.Notice } };

    pub fn poll(self: *Manager) ?Update {
        const job = self.job orelse return null;
        if (!job.done.load(.acquire)) return null;
        job.thread.join();
        self.job = null;
        const backend = job.backend;
        const result = job.result catch |err| {
            self.discard();
            self.refresh();
            job.destroy();
            return .{ .backend = backend, .result = .{ .notice = noticeFor(err) } };
        };
        switch (result) {
            .plan => |plan| {
                self.discard();
                self.prepared = job;
                return .{ .backend = backend, .result = .{ .confirm = .{ .details = job.details, .system = plan == .global } } };
            },
            .installed, .removed => {
                self.discard();
                self.refresh();
                job.destroy();
                return .{ .backend = backend, .result = .{ .notice = if (result == .installed) .installed else .removed } };
            },
        }
    }
};

pub fn noticeFor(err: anyerror) state.Notice {
    return switch (err) {
        error.RuntimeMissing => .runtime_missing,
        error.UnverifiedInstallation, error.AmbiguousInstallation => .ownership_unknown,
        error.InstallationChanged, error.AlreadyInstalled, error.NotInstalled => .changed,
        error.ManagerTimeout => .timed_out,
        else => .failed,
    };
}

const Job = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    io: Io,
    dir: Dir,
    env: *const Map,
    backend: Backend,
    request: Request,
    waker: base.Waker,
    thread: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror!Result = undefined,
    details: []const u8 = "",

    const Result = union(enum) { plan: Plan, installed, removed };

    fn destroy(self: *Job) void {
        self.arena.deinit();
        self.gpa.destroy(self);
    }

    fn run(self: *Job) void {
        self.result = self.execute();
        self.done.store(true, .release);
        self.waker.wake();
    }

    fn execute(self: *Job) !Result {
        const a = self.arena.allocator();
        const spec = try catalog.spec(self.backend);
        const env = self.env;
        switch (self.request) {
            .install => {
                if ((launch.resolve(a, self.io, env, self.dir, self.backend) catch |err| switch (err) {
                    error.FileNotFound => null,
                    else => return err,
                }) != null) return error.AlreadyInstalled;
                const tools = try discoverTools(a, self.io, env);
                const runner = (if (self.backend == .omp) tools.bun else tools.npm) orelse return error.RuntimeMissing;
                self.dir.createDir(self.io, catalog.directory, .default_dir) catch |err| switch (err) {
                    error.PathAlreadyExists => {},
                    else => return err,
                };
                const root = try self.openRoot();
                defer root.close(self.io);
                try packages.managed.install(a, self.io, root, spec, if (self.backend == .omp) .bun else .npm, runner, env);
                return .installed;
            },
            .prepare => {
                const found = try launch.resolve(a, self.io, env, self.dir, self.backend);
                if (found.managed) {
                    const root = try self.openRoot();
                    defer root.close(self.io);
                    const plan = try packages.managed.prepare(a, self.io, root, spec);
                    const path = try std.fmt.allocPrint(a, "{s}\n{s}", .{ spec.package, plan.entry });
                    self.details = path;
                    return .{ .plan = .{ .managed = plan } };
                }
                const tools = try discoverTools(a, self.io, env);
                const plan = try packages.global.prepare(a, self.io, tools, env, spec, found.display);
                const args = try plan.command(a);
                var description: std.Io.Writer.Allocating = .init(a);
                try description.writer.print("{s} · {s}\n{s}\n{s}\n", .{ @tagName(plan.manager), spec.package, plan.root, plan.executable });
                for (args, 0..) |arg, i| {
                    if (i != 0) try description.writer.writeByte(' ');
                    try std.json.Stringify.value(arg, .{}, &description.writer);
                }
                self.details = description.written();
                return .{ .plan = .{ .global = plan } };
            },
            .remove => |plan| switch (plan) {
                .managed => |value| {
                    const root = try self.openRoot();
                    defer root.close(self.io);
                    try packages.managed.remove(a, self.io, root, spec, value);
                    return .removed;
                },
                .global => |value| {
                    const actual = try launch.resolve(a, self.io, env, self.dir, self.backend);
                    if (actual.managed or !std.ascii.eqlIgnoreCase(actual.display, value.executable)) return error.InstallationChanged;
                    try packages.global.remove(a, self.io, try discoverTools(a, self.io, env), env, spec, value);
                    return .removed;
                },
            },
        }
    }

    fn openRoot(self: *Job) !Dir {
        const root = try self.dir.openDir(self.io, catalog.directory, .{ .follow_symlinks = false });
        errdefer root.close(self.io);
        if ((try root.stat(self.io)).kind != .directory) return error.InstallationChanged;
        return root;
    }
};

fn discoverTools(a: Allocator, io: Io, env: *const Map) !packages.global.Tools {
    var tools: packages.global.Tools = .{};
    if (try launch.find(a, io, env, "bun.exe")) |exe| tools.bun = .{ .exe = exe };
    if (try launch.find(a, io, env, "pnpm.exe")) |exe| tools.pnpm = .{ .exe = exe };
    if (try launch.find(a, io, env, "node.exe")) |node| {
        if (try launch.find(a, io, env, "node_modules/npm/bin/npm-cli.js")) |cli| tools.npm = .{ .exe = node, .prefix = cli };
        if (tools.pnpm == null) {
            if (try launch.find(a, io, env, "node_modules/pnpm/bin/pnpm.cjs")) |cli| tools.pnpm = .{ .exe = node, .prefix = cli };
        }
    }
    return tools;
}
