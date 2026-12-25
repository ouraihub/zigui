//! Source queues and live edges. The graph lock is also the reservation commit lock.
const std = @import("std");
const c = @import("../contracts/types.zig");
const Node = @import("graph.zig").Node;
const Target = @import("target.zig").Target;
const Ring = @import("queue.zig").Ring;
const Io = std.Io;

pub fn Source(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Item = T;
        const Readers = @import("readers.zig").Readers(T);
        pub const ReceiveRequest = Readers.Request;
        const Observable = @import("../ext/observable.zig").Observable(T);
        const Port = Target(T);
        const Edge = struct {
            id: u64,
            dest: *Port,
            options: LinkOptions,
            pending: Port.Pending,
            seen: u64 = 0,
            next: ?*Edge = null,
        };
        pub const LinkOptions = struct {
            filter: ?*const fn (T) bool = null,
            propagate_completion: bool = false,
            append: bool = true,
            max_messages: ?usize = null,
        };
        pub const Link = struct {
            owner: *Self,
            id: u64,
            /// Idempotent. The handle borrows its graph.
            pub fn unlink(l: Link) void {
                const g = l.owner.node.graph;
                g.lock();
                defer g.unlock();
                var slot = &l.owner.first;
                while (slot.*) |e| : (slot = &e.next) if (e.id == l.id) {
                    l.owner.remove(slot);
                    g.pump();
                    return;
                };
            }
        };
        pub const Reservation = struct {
            owner: *Self,
            id: u64,
            value: T,
            pub fn consume(r: Reservation) error{InvalidReservation}!T {
                const g = r.owner.node.graph;
                g.lock();
                defer g.unlock();
                if (r.owner.retain) {
                    if (!r.owner.available() or r.id != r.owner.version) return error.InvalidReservation;
                    return r.value;
                }
                if (r.owner.reserved != r.id or r.owner.node.aborting())
                    return error.InvalidReservation;
                r.owner.reserved = null;
                r.owner.commit();
                g.pump();
                return r.value;
            }
            pub fn release(r: Reservation) void {
                const g = r.owner.node.graph;
                g.lock();
                defer g.unlock();
                if (r.owner.reserved != r.id) return;
                r.owner.reserved = null;
                g.pump();
            }
        };
        node: *Node,
        ring: Ring(T),
        readers: Readers = .{},
        observable: ?*Observable = null,
        observable_mutex: Io.Mutex = .init,
        first: ?*Edge = null,
        serial: u64 = 0,
        version: u64 = 0,
        reserved: ?u64 = null,
        retain: bool = false,
        clone: ?*const fn (T) T = null,
        removed: ?*const fn (*Node, T) void = null,

        pub fn init(n: *Node, capacity: usize) std.mem.Allocator.Error!Self {
            return .{ .node = n, .ring = try .init(n.graph.allocator, capacity) };
        }
        pub fn asObservable(self: *Self) c.InitError!*Observable {
            return Observable.init(self);
        }
        /// Owner destroys edges before destroying any of the target blocks.
        pub fn deinit(self: *Self) void {
            const a = self.node.graph.allocator;
            if (self.observable) |adapter| a.destroy(adapter);
            while (self.first) |e| {
                self.first = e.next;
                a.destroy(e);
            }
            a.free(self.ring.data);
        }
        fn remove(self: *Self, slot: *?*Edge) void {
            const e = slot.*.?;
            e.dest.withdraw(&e.pending);
            slot.* = e.next;
            self.node.graph.allocator.destroy(e);
            self.node.trace(.unlinked);
        }
        /// Detach without propagating completion, under the graph lock.
        pub fn disconnect(self: *Self) void {
            while (self.first != null) self.remove(&self.first);
        }
        fn withdraw(self: *Self) void {
            var it = self.first;
            while (it) |e| : (it = e.next) e.dest.withdraw(&e.pending);
        }
        pub fn linkTo(self: *Self, dest: *Port, options: LinkOptions) c.LinkError!Link {
            const g = self.node.graph;
            g.lock();
            defer g.unlock();
            const handle = try self.linkLocked(dest, options);
            g.pump();
            return handle;
        }
        /// Used when the edge and its originating subscription must become visible together.
        pub fn linkLocked(self: *Self, dest: *Port, options: LinkOptions) c.LinkError!Link {
            const g = self.node.graph;
            if (dest.node.graph != g) return error.DifferentGraph;
            if (options.max_messages == 0) return error.InvalidOptions;
            // Only a finite, non-propagating edge may close a loop. Otherwise
            // a synchronous ring of storage blocks could monopolize pump().
            if (dest.node.reaches(self.node) and (options.max_messages == null or options.propagate_completion)) return error.Cycle;
            const e = try g.allocator.create(Edge);
            self.serial += 1;
            const handle: Link = .{ .owner = self, .id = self.serial };
            var slot = &self.first;
            if (options.append) {
                while (slot.*) |current| slot = &current.next;
            }
            e.* = .{
                .id = handle.id,
                .dest = dest,
                .options = options,
                .pending = .{ .source = self, .value = undefined },
                .next = slot.*,
            };
            slot.* = e;
            if (self.node.id != 0) self.node.trace(.linked);
            if (self.node.completion.finished()) {
                _ = self.route();
                self.propagate();
            }
            return handle;
        }
        pub fn reaches(self: *Self, wanted: *Node) bool {
            var it = self.first;
            while (it) |e| : (it = e.next) if (e.dest.node.reaches(wanted)) return true;
            return false;
        }
        pub fn push(self: *Self, value: T) void {
            if (self.retain and self.ring.len != 0) {
                self.withdraw();
                _ = self.ring.pop();
            }
            self.ring.append(value);
            self.version += 1;
        }
        pub fn commit(self: *Self) void {
            if (!self.retain) {
                self.withdraw();
                const item = self.ring.pop();
                if (self.removed) |notify| notify(self.node, item);
            }
            self.node.counters.delivered += 1;
            self.node.trace(.delivered);
        }
        fn delivered(self: *Self, e: *Edge) bool {
            e.seen = self.version;
            if (e.options.max_messages) |*left| {
                left.* -= 1;
                if (left.* == 0) return true;
            }
            return false;
        }
        /// A postponed edge keeps a candidate, never ownership of a removed head.
        pub fn route(self: *Self) bool {
            var changed = self.readers.deliver(self);
            var slot = &self.first;
            while (slot.*) |e| {
                if (e.pending.taken) {
                    e.pending.taken = false;
                    changed = true;
                    if (self.delivered(e)) {
                        self.remove(slot);
                        continue;
                    }
                }
                if (!e.dest.open()) {
                    self.remove(slot);
                    continue;
                }
                slot = &e.next;
            }
            if (self.ring.len == 0 or self.reserved != null) return changed;
            const item = self.ring.first();
            slot = &self.first;
            while (slot.*) |e| {
                if (self.retain and e.seen == self.version or
                    (e.options.filter != null and !e.options.filter.?(item)))
                {
                    slot = &e.next;
                    continue;
                }
                const value = if (self.clone) |clone| clone(item) else item;
                const status = e.dest.offerLocked(value);
                if (e.dest.offer_failure) |cause| {
                    self.node.stop(.faulted, cause);
                    return true;
                }
                switch (status) {
                    .accepted => {
                        self.commit();
                        if (self.delivered(e)) self.remove(slot) else slot = &e.next;
                        if (!self.retain) return true;
                        changed = true;
                    },
                    .permanently_declined => self.remove(slot),
                    .declined, .not_available => slot = &e.next,
                    .postponed => {
                        e.pending.value = value;
                        if (!e.dest.contains(&e.pending)) {
                            e.dest.enqueue(&e.pending);
                            changed = true;
                        }
                        slot = &e.next;
                    },
                }
            }
            return changed;
        }
        fn propagate(self: *Self) void {
            const n = self.node;
            while (self.first) |e| {
                if (e.options.propagate_completion and
                    !(e.pending.taken and e.options.max_messages == 1))
                {
                    e.dest.finish(if (n.goal == .faulted) n.completion.failures[0] else null);
                }
                self.remove(&self.first);
            }
        }
        /// Called with no producers left. Ordinary unread outputs delay normal completion.
        pub fn finish(self: *Self) bool {
            const n = self.node;
            if (n.aborting()) {
                n.counters.dropped += self.ring.len;
                self.reserved = null;
                self.ring.len = 0;
            } else if (!self.retain and self.ring.len != 0) return false;
            self.readers.close();
            self.propagate();
            n.finish();
            return true;
        }
        pub fn reserve(self: *Self) ?Reservation {
            const g = self.node.graph;
            g.lock();
            defer g.unlock();
            if (!self.available()) return null;
            // Retaining sources expose a non-exclusive snapshot, valid until overwritten.
            if (self.retain) return .{ .owner = self, .id = self.version, .value = self.copyHead() };
            self.withdraw();
            self.serial += 1;
            self.reserved = self.serial;
            return .{ .owner = self, .id = self.serial, .value = self.ring.first() };
        }
        /// Graph lock required.
        pub fn available(self: *Self) bool {
            return !self.node.aborting() and self.ring.len != 0 and self.reserved == null;
        }
        fn copyHead(self: *Self) T {
            const value = self.ring.first();
            return if (self.clone) |clone| clone(value) else value;
        }
        /// Graph lock required; caller has checked availability.
        pub fn readLocked(self: *Self) T {
            const value = self.copyHead();
            if (!self.retain) {
                self.commit();
                self.node.graph.pump();
            }
            return value;
        }
        /// Only test the current head. A mismatch cannot reorder later messages.
        pub fn tryReceiveIf(self: *Self, predicate: *const fn (T) bool) ?T {
            const g = self.node.graph;
            g.lock();
            defer g.unlock();
            if (!self.available() or !predicate(self.ring.first())) return null;
            return self.readLocked();
        }
        /// Drain one snapshot, never messages admitted by the resulting capacity wakeup.
        pub fn tryReceiveAll(self: *Self, buffer: []T) []T {
            const g = self.node.graph;
            g.lock();
            defer g.unlock();
            if (!self.available() or buffer.len == 0) return buffer[0..0];
            const items = buffer[0..@min(buffer.len, self.ring.len)];
            for (items) |*item| {
                item.* = self.copyHead();
                if (!self.retain) self.commit();
            }
            if (!self.retain) g.pump();
            return items;
        }
        pub fn outputAvailable(self: *Self, io: Io, timeout: Io.Timeout) error{ Canceled, Timeout }!bool {
            const deadline = timeout.toDeadline(io);
            const g = self.node.graph;
            try g.mutex.lock(io);
            defer g.unlock();
            while (true) {
                try io.checkCancel();
                if (self.available()) return true;
                if (self.node.aborting() or self.node.completion.finished()) return false;
                try g.changed.waitTimeout(io, &g.mutex, deadline);
            }
        }
        pub fn receiveTimeout(self: *Self, io: Io, timeout: Io.Timeout) (c.SendError || error{Timeout})!T {
            return self.read(io, null, timeout);
        }
        pub fn count(self: *Self) usize {
            const g = self.node.graph;
            g.lock();
            defer g.unlock();
            return self.ring.len;
        }
        pub fn tryReceive(self: *Self) ?T {
            const g = self.node.graph;
            g.lock();
            defer g.unlock();
            return if (self.available()) self.readLocked() else null;
        }
        /// Request storage must stay at a stable address through wait or cancel.
        pub fn receiveAsync(self: *Self, request: *ReceiveRequest) error{AlreadyRegistered}!void {
            const g = self.node.graph;
            g.lock();
            defer g.unlock();
            try self.readers.attach(self, request);
            if (self.node.completion.finished()) {
                _ = self.readers.deliver(self);
                self.readers.close();
            } else g.pump();
        }
        pub fn receive(self: *Self, io: Io) c.SendError!T {
            return self.read(io, null, .none) catch |err| switch (err) {
                error.Timeout => unreachable,
                else => |e| return e,
            };
        }
        pub fn receiveWithToken(
            self: *Self,
            token: *const c.Token,
            timeout: Io.Timeout,
        ) (c.SendError || error{ Timeout, DifferentGraph })!T {
            if (token.graph != self.node.graph) return error.DifferentGraph;
            return self.read(self.node.graph.io, token, timeout);
        }
        fn read(self: *Self, io: Io, token: ?*const c.Token, timeout: Io.Timeout) (c.SendError || error{Timeout})!T {
            const deadline = timeout.toDeadline(io);
            const g = self.node.graph;
            try g.mutex.lock(io);
            defer g.unlock();
            while (true) {
                try io.checkCancel();
                if (token) |tok| try tok.check();
                if (self.available()) return self.readLocked();
                if (self.node.aborting() or self.node.completion.finished()) return error.Closed;
                try g.changed.waitTimeout(io, &g.mutex, deadline);
            }
        }
        pub const Choice = struct { index: usize, value: T };
        /// Atomically consume from the first ready port, or wait until one becomes ready.
        pub fn choose(
            io: Io,
            sources: []const *Self,
        ) (c.SendError || error{DifferentGraph})!Choice {
            if (sources.len == 0) return error.Closed;
            const g = sources[0].node.graph;
            for (sources) |src| if (src.node.graph != g) return error.DifferentGraph;
            try g.mutex.lock(io);
            defer g.unlock();
            while (true) {
                try io.checkCancel();
                var pending = false;
                for (sources, 0..) |src, i| {
                    if (src.available()) return .{ .index = i, .value = src.readLocked() };
                    if (!src.node.aborting() and !src.node.completion.finished()) pending = true;
                }
                if (!pending) return error.Closed;
                try g.changed.wait(io, &g.mutex);
            }
        }
    };
}
