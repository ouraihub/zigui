//! Regression runner for selected WebAssembly/testsuite cases distilled by zwasm.
const std = @import("std");
const wasm = @import("zigui_wasm");
const path = @import("spec_options").path;
const t = std.testing;

const groups = [_][]const u8{
    "i32",    "i64",  "f32",   "f64", "block", "loop", "if", "br", "br_if", "br_table", "call",
    "return", "load", "store",
};

fn noImport(_: ?*anyopaque, _: []const u8, _: []const u8) ?wasm.Extern {
    return null;
}

const Check = enum { module, assert_invalid, assert_return, assert_trap, assert_exhaustion };
const Words = std.mem.TokenIterator(u8, .any);

const Spec = struct {
    module: ?wasm.Module = null,
    store: ?wasm.Store = null,
    instance: ?*wasm.Instance = null,

    fn reset(s: *Spec) void {
        if (s.store) |*store| store.deinit();
        if (s.module) |*module| module.deinit();
        s.* = .{};
    }

    fn run(s: *Spec, dir: std.Io.Dir, mode: Check, words: *Words) !void {
        const name = words.next() orelse return error.BadManifest;
        switch (mode) {
            .module, .assert_invalid => {
                if (words.next() != null or std.mem.indexOfAny(u8, name, "/\\:") != null)
                    return error.BadManifest;
                const bytes = try dir.readFileAlloc(t.io, name, t.allocator, .limited(1 << 20));
                defer t.allocator.free(bytes);
                if (mode == .assert_invalid) {
                    const parsed = wasm.parse(t.allocator, bytes);
                    if (parsed) |module| {
                        var owned = module;
                        owned.deinit();
                        return error.AcceptedInvalidModule;
                    } else |err| try t.expectEqual(error.Invalid, err);
                    return;
                }
                s.reset();
                s.module = try wasm.parse(t.allocator, bytes);
                s.store = try wasm.Store.init(t.allocator, .{ .max_memory_pages = 512 });
                s.store.?.fuel = 5_000_000;
                s.instance = try s.store.?.instantiate(&s.module.?, .{
                    .ctx = null,
                    .resolve = noImport,
                });
            },
            else => {
                const inst = s.instance orelse return error.MissingModule;
                const f = inst.func(name) orelse return error.MissingExport;
                var args: [64]u64 = undefined;
                var out: [64]u64 = undefined;
                if (f.type.params.len > args.len or f.type.results.len > out.len)
                    return error.BadManifest;
                const input = args[0..f.type.params.len];
                const result = out[0..f.type.results.len];
                if (input.len == 0) {
                    if (!std.mem.eql(u8, words.peek() orelse "", "->")) {
                        if (words.peek()) |word| {
                            if (!std.mem.eql(u8, word, "()")) return error.BadManifest;
                            _ = words.next();
                        }
                    }
                }
                for (input, f.type.params) |*slot, ty| {
                    slot.* = try exact(try bitsToken(words.next() orelse return error.BadManifest, ty));
                }
                s.store.?.fuel = 5_000_000;
                const called = s.store.?.call(f, input, result);
                switch (mode) {
                    .assert_exhaustion => try t.expectError(error.StackExhausted, called),
                    .assert_trap => if (called) |_| return error.ExpectedTrap else |err| {
                        if (err == error.OutOfFuel or err == error.StackExhausted) return err;
                    },
                    .assert_return => {
                        try called;
                        if (!std.mem.eql(u8, words.next() orelse "", "->")) return error.BadManifest;
                        if (result.len == 0 and !std.mem.eql(u8, words.next() orelse "", "()"))
                            return error.BadManifest;
                        for (result, f.type.results) |got, ty| {
                            const token = words.next() orelse return error.BadManifest;
                            try match(got, ty, try bitsToken(token, ty));
                        }
                    },
                    else => unreachable,
                }
                if (words.next() != null) return error.BadManifest;
            },
        }
    }
};

fn bitsToken(token: []const u8, ty: wasm.ValType) ![]const u8 {
    // The distilled manifest represents opaque externrefs as i64 tokens.
    const key = if (ty == .externref) "i64" else @tagName(ty);
    if (token.len <= key.len or token[key.len] != ':' or
        !std.mem.startsWith(u8, token, key)) return error.BadManifest;
    return token[key.len + 1 ..];
}

fn exact(bits: []const u8) !u64 {
    if (std.mem.startsWith(u8, bits, "-")) return @bitCast(try std.fmt.parseInt(i64, bits, 10));
    return std.fmt.parseInt(u64, bits, 10);
}

fn match(got: u64, ty: wasm.ValType, bits: []const u8) !void {
    if (!std.mem.startsWith(u8, bits, "nan:")) {
        const want = try exact(bits);
        return t.expectEqual(if (ty == .i32 or ty == .f32) want & 0xffff_ffff else want, got);
    }
    const magnitude: u64, const quiet: u64 = switch (ty) {
        .f32 => .{ 0x7fff_ffff, 0x7fc0_0000 },
        .f64 => .{ 0x7fff_ffff_ffff_ffff, 0x7ff8_0000_0000_0000 },
        else => return error.BadManifest,
    };
    if (std.mem.eql(u8, bits, "nan:canonical")) return t.expectEqual(quiet, got & magnitude);
    if (std.mem.eql(u8, bits, "nan:arithmetic")) return t.expectEqual(quiet, got & quiet);
    return error.BadManifest;
}

test "selected spec groups cover execution, traps and validation" {
    const root = try std.Io.Dir.cwd().openDir(t.io, path, .{});
    defer root.close(t.io);
    var checks: usize = 0;
    var skips: usize = 0;
    for (groups) |group| {
        const dir = try root.openDir(t.io, group, .{});
        defer dir.close(t.io);
        const manifest = try dir.readFileAlloc(t.io, "manifest.txt", t.allocator, .limited(1 << 20));
        defer t.allocator.free(manifest);
        var spec: Spec = .{};
        defer spec.reset();
        var lines = std.mem.splitScalar(u8, manifest, '\n');
        var index: usize = 0;
        const before = checks;
        while (lines.next()) |line| {
            index += 1;
            var words = std.mem.tokenizeAny(u8, line, " \r\t");
            const command = words.next() orelse continue;
            if (std.mem.eql(u8, command, "skip-adr-skip_text_format_parser")) {
                skips += 1;
                continue;
            }
            const mode = std.meta.stringToEnum(Check, command) orelse return error.BadManifest;
            spec.run(dir, mode, &words) catch |err| {
                std.debug.print("{s}:{d}: {s}: {s}\n", .{ group, index, @errorName(err), line });
                return err;
            };
            if (mode != .module) checks += 1;
        }
        try t.expect(checks > before);
    }
    std.debug.print("Wasm spec subset: {d} assertions, {d} text-only skips\n", .{ checks, skips });
}
