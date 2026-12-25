//! Only external sources need heap-backed postponed records. Built-in links
//! use embedded records, and waiting senders use stack records.
const graph = @import("graph.zig");
const message = @import("../contracts/message.zig");
const c = @import("../contracts/types.zig");
const Target = @import("target.zig").Target;

pub fn External(comptime T: type) type {
    return struct {
        const Self = @This();
        const Port = Target(T);
        const Deferred = graph.Deferred;
        item: Deferred = .{ .step = step, .destroy = destroy },
        target: *Port,
        pending: Port.Pending,

        pub fn offer(port: *Port, header: message.MessageHeader, value: T, src: ?message.MessageSource(T), consume_to_accept: bool) anyerror!c.Offer {
            if (!header.valid()) return error.InvalidHeader;
            if (src == null and consume_to_accept) return error.MissingSource;
            const node = port.node;
            const g = node.graph;
            g.lock();
            defer g.unlock();
            if (!port.open()) return .permanently_declined;
            const admission = if (port.admit) |check| check(port) else c.Offer.accepted;
            if (admission == .accepted) {
                const actual = if (consume_to_accept) (try src.?.consume(src.?.context, header)) orelse return .not_available else value;
                const status = port.commitAdmitted(actual);
                if (status == .accepted or port.offer_failure != null) g.pump();
                if (port.offer_failure) |err| return err;
                return status;
            }
            const producer = src orelse return .declined;
            var slot = &node.offers;
            var pending: usize = 0;
            while (slot.*) |existing| : (slot = &existing.next) {
                if (existing.step != step) continue;
                const prev: *Self = @fieldParentPtr("item", existing);
                if (prev.target != port) continue;
                pending += 1;
                if (prev.pending.external.?.context == producer.context and prev.pending.header.id == header.id) return .postponed;
            }
            if (pending >= node.external_limit) return .declined;
            const entry = try g.allocator.create(Self);
            entry.* = .{ .target = port, .pending = .{ .value = value, .external = producer, .header = header } };
            slot.* = &entry.item;
            if (admission == .postponed) port.enqueue(&entry.pending) else node.counters.postponed += 1;
            g.pump();
            return .postponed;
        }

        fn step(item: *Deferred, node: *graph.Node) bool {
            const self: *Self = @fieldParentPtr("item", item);
            const p = &self.pending;
            if (p.taken) return true;
            const port = self.target;
            const src = p.external.?;
            if (!port.open()) {
                port.withdraw(p);
                if (p.retired) return true;
                if (!p.held) _ = p.reserveExternal(node);
                p.releaseExternal(node);
                return true;
            }
            if (p.retired) {
                port.withdraw(p);
                return true;
            }
            if (port.contains(p) or port.admit.?(port) != .accepted) return false;
            const value = src.consume(src.context, p.header) catch |err| {
                node.stop(.faulted, err);
                return true;
            } orelse return true;
            // Admission and commit share one graph lock.
            _ = port.commitAdmitted(value);
            return true;
        }
        fn destroy(item: *Deferred, node: *graph.Node) void {
            const self: *Self = @fieldParentPtr("item", item);
            node.graph.allocator.destroy(self);
        }
    };
}
