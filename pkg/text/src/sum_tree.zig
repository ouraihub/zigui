//! Persistent B+ sequence with cached, ordered subtree summaries.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Dimension = enum { bytes, lines, utf16 };
pub const Bias = enum { left, right };

/// `Summary` provides zero(), fromItem(item), associative add(left, right),
/// and measure(dim), which is additive in each dimension used for seeking.
/// Items are copied as values; the tree does not own resources referenced by an item.
/// Clones share nodes, and all handles sharing nodes must stay on the same thread.
pub fn SumTree(comptime Item: type, comptime Summary: type) type {
    return struct {
        const Self = @This();
        pub const branch_factor = 6;
        const capacity = 2 * branch_factor;
        const EditError = Allocator.Error || error{InvalidIndex};
        pub const Cursor = struct { index: usize };
        pub const Location = struct { index: usize, prefix: Summary, item: ?*const Item };

        const Node = struct {
            refs: usize = 1,
            height: u8,
            count: usize,
            len: usize,
            summary: Summary,

            fn retain(node: *Node) *Node {
                node.refs += 1;
                return node;
            }

            fn release(node: *Node, allocator: Allocator) void {
                node.refs -= 1;
                if (node.refs != 0) return;
                if (node.height == 0) {
                    const leaf: *Leaf = @alignCast(@fieldParentPtr("node", node));
                    allocator.destroy(leaf);
                } else {
                    const branch: *Branch = @alignCast(@fieldParentPtr("node", node));
                    for (branch.children[0..node.count]) |child| child.release(allocator);
                    allocator.destroy(branch);
                }
            }

            fn items(node: *const Node) []const Item {
                const leaf: *const Leaf = @alignCast(@fieldParentPtr("node", node));
                return leaf.items[0..node.count];
            }

            fn children(node: *const Node) []const *Node {
                const branch: *const Branch = @alignCast(@fieldParentPtr("node", node));
                return branch.children[0..node.count];
            }
        };
        const Leaf = struct { node: Node, items: [capacity]Item };
        const Branch = struct { node: Node, children: [capacity]*Node };
        const Split = struct { left: ?*Node, right: ?*Node };
        const Joined = struct { left: *Node, right: ?*Node = null };

        allocator: Allocator,
        root: ?*Node = null,

        pub fn init(allocator: Allocator) Self {
            return .{ .allocator = allocator };
        }

        /// Builds a tree in linear time from exactly `count` calls to iterator.next().
        pub fn fromIterator(allocator: Allocator, count: usize, iterator: anytype) Allocator.Error!Self {
            var result = init(allocator);
            result.root = try build(allocator, count, iterator);
            return result;
        }

        pub fn clone(self: *const Self) Self {
            return .{ .allocator = self.allocator, .root = if (self.root) |node| node.retain() else null };
        }

        pub fn deinit(self: *Self) void {
            if (self.root) |node| node.release(self.allocator);
            self.* = undefined;
        }

        pub fn len(self: *const Self) usize {
            return if (self.root) |node| node.len else 0;
        }

        pub fn summary(self: *const Self) Summary {
            return if (self.root) |node| node.summary else Summary.zero();
        }

        pub fn at(self: *const Self, index: usize) ?Item {
            return if (self.itemAt(index)) |item| item.* else null;
        }

        fn itemAt(self: *const Self, index: usize) ?*const Item {
            var node = self.root orelse return null;
            if (index >= node.len) return null;
            var remaining = index;
            while (node.height != 0) {
                for (node.children()) |child| {
                    if (remaining < child.len) {
                        node = child;
                        break;
                    }
                    remaining -= child.len;
                } else unreachable;
            }
            return &node.items()[remaining];
        }

        /// Calls visitor.visit(*const Item) on the half-open index range.
        pub fn visitRange(self: *const Self, start: usize, end: usize, visitor: anytype) void {
            std.debug.assert(start <= end and end <= self.len());
            if (start != end) visitNode(self.root.?, start, end, visitor);
        }

        fn visitNode(node: *const Node, start: usize, end: usize, visitor: anytype) void {
            if (node.height == 0) {
                for (node.items()[start..end]) |*item| visitor.visit(item);
                return;
            }
            var base: usize = 0;
            for (node.children()) |child| {
                const next = base + child.len;
                if (start < next) visitNode(child, start -| base, @min(end, next) - base, visitor);
                if (end <= next) return;
                base = next;
            }
        }

        pub fn append(self: *Self, item: Item) Allocator.Error!void {
            self.insert(self.len(), item) catch |err| switch (err) {
                error.InvalidIndex => unreachable,
                error.OutOfMemory => return error.OutOfMemory,
            };
        }

        pub fn insert(self: *Self, index: usize, item: Item) EditError!void {
            if (index > self.len()) return error.InvalidIndex;
            const leaf = try makeNode(Item, self.allocator, &.{item});
            defer leaf.release(self.allocator);
            try self.splice(index, index, leaf);
        }

        pub fn remove(self: *Self, index: usize) EditError!Item {
            const removed = self.at(index) orelse return error.InvalidIndex;
            try self.splice(index, index + 1, null);
            return removed;
        }

        /// Replaces an item range with `count` items from an iterator, or leaves the tree unchanged on error.
        pub fn replaceRange(self: *Self, start: usize, end: usize, count: usize, iterator: anytype) EditError!void {
            if (start > end or end > self.len()) return error.InvalidIndex;
            if (start == end and count == 0) return;
            const added = try build(self.allocator, count, iterator);
            defer if (added) |node| node.release(self.allocator);
            try self.splice(start, end, added);
        }

        /// At a boundary, left selects the preceding item and right the following one.
        pub fn seek(self: *const Self, dim: Dimension, target: u64, bias: Bias) Cursor {
            return .{ .index = self.locate(dim, target, bias).index };
        }

        /// Returns the prefix before the item and borrows the item until mutation or deinit.
        pub fn locate(self: *const Self, dim: Dimension, target: u64, bias: Bias) Location {
            var node = self.root orelse return .{ .index = 0, .prefix = Summary.zero(), .item = null };
            var prefix = Summary.zero();
            var index: usize = 0;
            while (node.height != 0) {
                for (node.children()) |child| {
                    const through = Summary.add(prefix, child.summary);
                    if (target <= through.measure(dim)) {
                        node = child;
                        break;
                    }
                    prefix = through;
                    index += child.len;
                } else return .{ .index = index, .prefix = prefix, .item = null };
            }
            for (node.items()) |*item| {
                const through = Summary.add(prefix, Summary.fromItem(item.*));
                const end = through.measure(dim);
                if (target <= end) {
                    // Do not skip zero-width items following a boundary.
                    if (bias == .right and target == end and prefix.measure(dim) < target)
                        return .{ .index = index + 1, .prefix = through, .item = self.itemAt(index + 1) };
                    return .{ .index = index, .prefix = prefix, .item = item };
                }
                prefix = through;
                index += 1;
            }
            return .{ .index = index, .prefix = prefix, .item = null };
        }

        fn splice(self: *Self, start: usize, end: usize, added: ?*Node) Allocator.Error!void {
            const allocator = self.allocator;
            const left = try split(allocator, self.root, start);
            defer if (left.left) |node| node.release(allocator);
            defer if (left.right) |node| node.release(allocator);
            const right = try split(allocator, left.right, end - start);
            defer if (right.left) |node| node.release(allocator);
            defer if (right.right) |node| node.release(allocator);
            const head = try join(allocator, left.left, added);
            defer if (head) |node| node.release(allocator);
            const root = try join(allocator, head, right.right);
            if (self.root) |node| node.release(allocator);
            self.root = root;
        }

        // Split and join take borrowed roots and return owned roots. Only nodes
        // on the cut edges and the joining spines are rebuilt.
        fn split(allocator: Allocator, root: ?*Node, index: usize) Allocator.Error!Split {
            const node = root orelse return .{ .left = null, .right = null };
            if (index == 0) return .{ .left = null, .right = node.retain() };
            if (index == node.len) return .{ .left = node.retain(), .right = null };
            if (node.height == 0) {
                const left = try makeNode(Item, allocator, node.items()[0..index]);
                errdefer left.release(allocator);
                return .{ .left = left, .right = try makeNode(Item, allocator, node.items()[index..]) };
            }

            const children = node.children();
            var remaining = index;
            for (children, 0..) |child, i| {
                if (remaining <= child.len) {
                    const middle = try split(allocator, child, remaining);
                    defer if (middle.left) |left| left.release(allocator);
                    defer if (middle.right) |right| right.release(allocator);
                    const before = try rootFromChildren(allocator, children[0..i]);
                    defer if (before) |left| left.release(allocator);
                    const after = try rootFromChildren(allocator, children[i + 1 ..]);
                    defer if (after) |right| right.release(allocator);
                    const left = try join(allocator, before, middle.left);
                    errdefer if (left) |part| part.release(allocator);
                    return .{ .left = left, .right = try join(allocator, middle.right, after) };
                }
                remaining -= child.len;
            }
            unreachable;
        }

        fn rootFromChildren(allocator: Allocator, children: []const *Node) Allocator.Error!?*Node {
            return switch (children.len) {
                0 => null,
                1 => children[0].retain(),
                else => try makeNode(*Node, allocator, children),
            };
        }

        fn join(allocator: Allocator, left: ?*Node, right: ?*Node) Allocator.Error!?*Node {
            const a = left orelse return if (right) |node| node.retain() else null;
            const b = right orelse return a.retain();
            const nodes = try merge(allocator, a, b);
            if (nodes.right) |second| {
                defer nodes.left.release(allocator);
                defer second.release(allocator);
                return try makeNode(*Node, allocator, &.{ nodes.left, second });
            }
            return nodes.left;
        }

        // Returns one or two nodes at the greater input height. A node that
        // might be underfull is merged at equal height before becoming a child.
        fn merge(allocator: Allocator, left: *Node, right: *Node) Allocator.Error!Joined {
            if (left.height == right.height) {
                if (left.count + right.count > capacity and @min(left.count, right.count) >= branch_factor)
                    return .{ .left = left.retain(), .right = right.retain() };
                return if (left.height == 0)
                    pack(Item, allocator, left.items(), right.items())
                else
                    pack(*Node, allocator, left.children(), right.children());
            }

            const taller = if (left.height > right.height) left else right;
            const children = taller.children();
            const edge = if (taller == left) children.len - 1 else 0;
            const inside = if (taller == left)
                try merge(allocator, children[edge], right)
            else
                try merge(allocator, left, children[edge]);
            defer inside.left.release(allocator);
            defer if (inside.right) |node| node.release(allocator);
            var combined: [capacity + 1]*Node = undefined;
            @memcpy(combined[0..edge], children[0..edge]);
            combined[edge] = inside.left;
            var next = edge + 1;
            if (inside.right) |node| {
                combined[next] = node;
                next += 1;
            }
            @memcpy(combined[next..][0 .. children.len - edge - 1], children[edge + 1 ..]);
            return pack(*Node, allocator, combined[0 .. next + children.len - edge - 1], &.{});
        }

        fn pack(comptime T: type, allocator: Allocator, a: []const T, b: []const T) Allocator.Error!Joined {
            var combined: [2 * capacity]T = undefined;
            const len_total = a.len + b.len;
            @memcpy(combined[0..a.len], a);
            @memcpy(combined[a.len..len_total], b);
            if (len_total <= capacity) return .{ .left = try makeNode(T, allocator, combined[0..len_total]) };
            const mid = len_total / 2;
            const left = try makeNode(T, allocator, combined[0..mid]);
            errdefer left.release(allocator);
            return .{ .left = left, .right = try makeNode(T, allocator, combined[mid..len_total]) };
        }

        fn makeNode(comptime T: type, allocator: Allocator, values: []const T) Allocator.Error!*Node {
            if (T == Item) {
                const leaf = try allocator.create(Leaf);
                leaf.node = .{ .height = 0, .count = values.len, .len = values.len, .summary = Summary.zero() };
                @memcpy(leaf.items[0..values.len], values);
                for (values) |item| leaf.node.summary = Summary.add(leaf.node.summary, Summary.fromItem(item));
                return &leaf.node;
            } else {
                const branch = try allocator.create(Branch);
                branch.node = .{ .height = values[0].height + 1, .count = values.len, .len = 0, .summary = Summary.zero() };
                for (values, 0..) |child, i| {
                    branch.children[i] = child.retain();
                    branch.node.len += child.len;
                    branch.node.summary = Summary.add(branch.node.summary, child.summary);
                }
                return &branch.node;
            }
        }

        fn build(allocator: Allocator, count: usize, iterator: anytype) Allocator.Error!?*Node {
            if (count == 0) return null;
            if (count <= capacity) return try buildLevel(allocator, count, 0, iterator);
            var child_capacity: usize = capacity;
            while (1 + (count - 1) / child_capacity > capacity) child_capacity *= capacity;
            return try buildLevel(allocator, count, child_capacity, iterator);
        }

        fn buildLevel(allocator: Allocator, count: usize, child_capacity: usize, iterator: anytype) Allocator.Error!*Node {
            if (child_capacity == 0) {
                const leaf = try allocator.create(Leaf);
                leaf.node = .{ .height = 0, .count = count, .len = count, .summary = Summary.zero() };
                for (leaf.items[0..count]) |*item| {
                    item.* = iterator.next();
                    leaf.node.summary = Summary.add(leaf.node.summary, Summary.fromItem(item.*));
                }
                return &leaf.node;
            }
            const child_count = 1 + (count - 1) / child_capacity;
            const next_capacity = if (child_capacity == capacity) 0 else child_capacity / capacity;
            var children: [capacity]*Node = undefined;
            var built: usize = 0;
            defer for (children[0..built]) |child| child.release(allocator);
            while (built < child_count) : (built += 1) {
                const child_len = count / child_count + @as(usize, @intFromBool(built < count % child_count));
                children[built] = try buildLevel(allocator, child_len, next_capacity, iterator);
            }
            return makeNode(*Node, allocator, children[0..built]);
        }
    };
}
