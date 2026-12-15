//! Shared tests run once. Suites with host prerequisites get distinct test-only roots
//! so a cached daily skip can never satisfy a release prerequisite.
const std = @import("std");
const Build = std.Build;
const Step = Build.Step;
const Module = Build.Module;

pub const Suites = struct {
    common: *Step,
    daily: *Step,
    integration: *Step,
    release: ?*Step,
    local_policy: *Module,
    release_policy: *Module,

    /// Release always uses strict prerequisites, independently of the developer option.
    pub fn init(b: *Build, target: Build.ResolvedTarget, update_snapshots: bool) Suites {
        const strict = b.option(bool, "strict-tests", "Require local test prerequisites") orelse false;
        const common = b.step("test-core", "Run suites shared by daily and release tests");
        const daily = b.step("test", "Run windowless tests and report missing prerequisites");
        const integration = b.step("test-integration", "Exercise links, local ZLS and formatter policy");
        const release = b.step("test-release", "Verify Windows release with required prerequisites");
        daily.dependOn(common);
        const enabled = target.result.os.tag == .windows and b.graph.host.result.os.tag == .windows;
        const pinned = std.mem.eql(u8, @import("builtin").zig_version_string, "0.17.1");
        if (!enabled) {
            release.dependOn(&b.addFail("test-release requires a Windows host and target").step);
        } else if (!pinned) {
            release.dependOn(&b.addFail("test-release requires Zig 0.17.1").step);
        } else if (update_snapshots) {
            release.dependOn(&b.addFail("test-release cannot update snapshot baselines").step);
        } else {
            const fmt = b.addFmt(.{ .check = true, .paths = &.{
                b.path("build.zig"), b.path("app"),   b.path("pkg"),
                b.path("tests"),     b.path("tools"), b.path("examples"),
            } });
            release.dependOn(&fmt.step);
            release.dependOn(common);
        }
        const required = policy(b, true);
        return .{
            .common = common,
            .daily = daily,
            .integration = integration,
            .release = if (enabled and pinned and !update_snapshots) release else null,
            .local_policy = if (strict) required else policy(b, false),
            .release_policy = required,
        };
    }

    fn policy(b: *Build, strict: bool) *Module {
        const options = b.addOptions();
        options.addOption(bool, "strict", strict);
        const module = b.createModule(.{ .root_source_file = b.path("tests/support/prerequisites.zig") });
        module.addOptions("policy_options", options);
        return module;
    }

    fn testRoot(source: *Module, requirements: *Module) *Module {
        // Module.init(.existing) shares the import table. Only the test copy may gain imports.
        const b = source.owner;
        const root = b.allocator.create(Module) catch @panic("OOM");
        root.init(b, .{ .existing = source });
        root.import_table = source.import_table.clone(b.allocator) catch @panic("OOM");
        root.cached_graph = .{ .modules = &.{}, .names = &.{} };
        root.addImport("test_policy", requirements);
        return root;
    }

    fn run(root: *Module, filters: []const []const u8) *Step.Run {
        const b = root.owner;
        const unit = b.addTest(.{ .root_module = root, .filters = filters });
        const runner = b.addRunArtifact(unit);
        runner.setCwd(b.path("."));
        runner.has_side_effects = true; // Permissions, drives, fonts and installed tools can change.
        return runner;
    }

    /// Return the regular runner for the existing module-specific targets.
    pub fn environment(
        self: Suites,
        source: *Module,
        group: enum { daily, desktop, native },
    ) *Step.Run {
        const root = testRoot(source, self.local_policy);
        const local = run(root, &.{});
        if (group == .daily) self.daily.dependOn(&local.step);
        if (group != .native) {
            const focused = run(root, &.{"[integration]"});
            self.integration.dependOn(&focused.step);
        }
        if (self.release) |release| {
            const required = if (self.release_policy == self.local_policy)
                local
            else
                run(testRoot(source, self.release_policy), &.{});
            release.dependOn(&required.step);
        }
        return local;
    }
};
