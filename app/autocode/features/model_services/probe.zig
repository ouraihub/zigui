//! Background provider discovery. A job owns its request inputs until it is joined.
const std = @import("std");
const api = @import("autocode_model_services_contract");
const provider = @import("zigui_model_provider");
const base = @import("zigui_base");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Job = struct {
    gpa: Allocator,
    io: Io,
    waker: base.Waker,
    target: api.Target,
    revision: u64,
    mode: Mode,
    url: []u8,
    protocol: provider.Protocol,
    credentials: [provider.max_keys]Credential = undefined,
    credential_len: usize = 0,
    checks: [provider.max_keys]api.KeyCheck = undefined,
    check_len: usize = 0,
    models: ?[]const []const u8 = null,
    tls_failed: bool = false,
    complete: std.atomic.Value(bool) = .init(false),
    token: base.CancelToken = .{},
    thread: std.Thread = undefined,

    pub const Mode = enum { detect, sync };
    const Credential = struct { id: u32, ciphertext: []u8 };

    pub fn start(a: Allocator, io: Io, waker: base.Waker, target: api.Target, revision: u64, mode: Mode, route: []const u8, protocol: provider.Protocol, keys: []const provider.Key) !*Job {
        const first = for (keys, 0..) |key, i| {
            if (key.enabled) break i;
        } else return error.ProviderKeyMissing;
        const self = try a.create(Job);
        errdefer a.destroy(self);
        const url = try provider.modelsUrl(a, route, protocol);
        errdefer a.free(url);
        self.* = .{ .gpa = a, .io = io, .waker = waker, .target = target, .revision = revision, .mode = mode, .url = url, .protocol = protocol };
        errdefer self.freeCredentials();
        for (keys[first..]) |key| {
            if (!key.enabled) continue;
            const ciphertext = try a.dupe(u8, key.ciphertext);
            self.credentials[self.credential_len] = .{ .id = key.id, .ciphertext = ciphertext };
            self.credential_len += 1;
            if (mode == .sync) break;
        }
        self.token.setTimeout(io, 20_000);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    pub fn cancel(self: *Job) void {
        self.token.cancel();
    }

    pub fn isComplete(self: *const Job) bool {
        return self.complete.load(.acquire);
    }

    pub fn close(self: *Job) void {
        self.thread.join();
        if (self.models) |models| provider.freeModels(self.gpa, models);
        self.gpa.free(self.url);
        self.freeCredentials();
        self.gpa.destroy(self);
    }

    fn run(self: *Job) void {
        defer {
            self.complete.store(true, .release);
            self.waker.wake();
        }
        for (self.credentials[0..self.credential_len]) |credential| {
            if (self.token.isCanceled()) return;
            if (self.probe(credential)) |models| {
                if (self.mode == .sync) {
                    self.models = models;
                    return;
                }
                self.checks[self.check_len] = .{ .id = credential.id, .result = .{ .success = models.len } };
                provider.freeModels(self.gpa, models);
            } else |err| {
                if (self.mode == .sync) {
                    self.tls_failed = err == error.ProviderTlsFailed;
                    return;
                }
                self.checks[self.check_len] = .{ .id = credential.id, .result = switch (err) {
                    error.ProviderUnauthorized => .unauthorized,
                    error.ProviderTlsFailed => .tls_failed,
                    error.Timeout => .timeout,
                    else => .failed,
                } };
            }
            self.check_len += 1;
        }
    }

    fn probe(self: *Job, credential: Credential) ![]const []const u8 {
        try self.token.check(self.io);
        var secret: api.Secret = .{ .allocator = self.gpa, .bytes = try provider.unseal(self.gpa, credential.ciphertext) };
        defer secret.deinit();
        return provider.discover(self.gpa, self.io, self.url, self.protocol, secret.bytes, &self.token);
    }

    fn freeCredentials(self: *Job) void {
        for (self.credentials[0..self.credential_len]) |credential| self.gpa.free(credential.ciphertext);
    }
};
