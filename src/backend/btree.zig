//! Copy-on-Write B-tree for persistent in-memory snapshots and MVCC transactions.
//!
//! Nodes created during the active transaction (`node.tx_id == tx_id`) are mutated
//! in place; nodes from earlier committed versions are cloned along the root-to-leaf
//! path so concurrent readers never observe partial mutations.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const codec = @import("../codec.zig");
const epoch = @import("epoch.zig");

pub const max_keys: usize = 32;
pub const min_keys: usize = max_keys / 2;
pub const max_children: usize = max_keys + 1;
pub const max_depth: usize = 16;

comptime {
    assert(max_keys >= 4);
    assert(max_keys % 2 == 0);
}

pub const Tracker = struct {
    tx_id: u64,
    allocated: std.ArrayList(Entry) = .empty,
    replaced: std.ArrayList(Entry) = .empty,

    pub const Entry = struct {
        ptr: *anyopaque,
        destroy: epoch.DestroyFn,
    };

    pub fn init(tx_id: u64) Tracker {
        assert(tx_id > 0);
        return .{ .tx_id = tx_id };
    }

    pub fn deinit(self: *Tracker, gpa: Allocator) void {
        self.allocated.deinit(gpa);
        self.replaced.deinit(gpa);
        self.* = undefined;
    }

    /// Commits tracked changes using pre-reserved epoch capacity (infallible).
    pub fn commitAssumeCapacity(self: *Tracker, collector: *epoch.Epoch) void {
        self.allocated.clearRetainingCapacity();
        for (self.replaced.items) |entry| {
            collector.retireAssumeCapacity(entry.ptr, entry.destroy);
        }
        self.replaced.clearRetainingCapacity();
    }

    /// Commits tracked changes when no concurrent readers exist (e.g. startup recovery).
    pub fn commitImmediate(self: *Tracker, gpa: Allocator) void {
        self.allocated.clearRetainingCapacity();
        for (self.replaced.items) |entry| {
            entry.destroy(gpa, entry.ptr);
        }
        self.replaced.clearRetainingCapacity();
    }

    /// Commits tracked changes: newly allocated nodes belong to the live tree,
    /// replaced nodes are scheduled for RCU reclamation.
    pub fn commit(self: *Tracker, gpa: Allocator, collector: *epoch.Epoch) Allocator.Error!void {
        try collector.reserve(gpa, self.replaced.items.len);
        self.commitAssumeCapacity(collector);
    }

    /// Rolls back tracked changes: frees all nodes allocated in this transaction
    /// and leaves previously committed nodes intact.
    pub fn rollback(self: *Tracker, gpa: Allocator) void {
        for (self.allocated.items) |entry| {
            entry.destroy(gpa, entry.ptr);
        }
        self.allocated.clearRetainingCapacity();
        self.replaced.clearRetainingCapacity();
    }

    fn recordAllocated(self: *Tracker, gpa: Allocator, ptr: *anyopaque, destroy: epoch.DestroyFn) !void {
        try self.allocated.append(gpa, .{ .ptr = ptr, .destroy = destroy });
    }

    fn recordReplaced(self: *Tracker, gpa: Allocator, ptr: *anyopaque, destroy: epoch.DestroyFn) !void {
        try self.replaced.append(gpa, .{ .ptr = ptr, .destroy = destroy });
    }
};

pub fn BTree(comptime K: type, comptime V: type) type {
    return struct {
        root: ?*Node = null,
        count: u32 = 0,

        const Self = @This();

        pub const Node = struct {
            tx_id: u64,
            is_leaf: bool,
            len: u16,
            keys: [max_keys]K,
            payload: union {
                values: [max_keys]V,
                children: [max_children]*Node,
            },
        };

        pub const PutResult = struct {
            replaced: ?V,
        };

        pub const DeleteResult = struct {
            removed: ?V,
        };

        pub const Iterator = struct {
            stack_nodes: [max_depth]*const Node = undefined,
            stack_indices: [max_depth]u16 = undefined,
            depth: usize = 0,
            end_key: ?K = null,
            inclusive_end: bool = true,

            pub const Item = struct {
                key: K,
                value: V,
            };

            pub fn next(it: *Iterator) ?Item {
                while (it.depth > 0) {
                    const top = it.depth - 1;
                    const node = it.stack_nodes[top];
                    const idx = it.stack_indices[top];

                    if (node.is_leaf) {
                        if (idx >= node.len) {
                            it.depth -= 1;
                            continue;
                        }
                        const key = node.keys[idx];
                        if (it.end_key) |end| {
                            const cmp = codec.order(K, key, end);
                            if (cmp == .gt or (cmp == .eq and !it.inclusive_end)) {
                                it.depth = 0;
                                return null;
                            }
                        }
                        it.stack_indices[top] = idx + 1;
                        return .{ .key = key, .value = node.payload.values[idx] };
                    } else {
                        if (idx > node.len) {
                            it.depth -= 1;
                            continue;
                        }
                        it.stack_indices[top] = idx + 1;
                        const child = node.payload.children[idx];
                        assert(it.depth < max_depth);
                        it.stack_nodes[it.depth] = child;
                        it.stack_indices[it.depth] = 0;
                        it.depth += 1;
                    }
                }
                return null;
            }
        };

        pub fn destroyNode(gpa: Allocator, ptr: *anyopaque) void {
            const node: *Node = @ptrCast(@alignCast(ptr));
            freeNodeKeys(gpa, node);
            gpa.destroy(node);
        }

        fn freeNodeKeys(gpa: Allocator, node: *Node) void {
            if (comptime !codec.hasAllocations(K)) return;
            for (node.keys[0..node.len]) |k| codec.free(K, gpa, k);
        }

        /// Frees all nodes in the tree. Does not free values owned elsewhere.
        pub fn deinitNodes(self: *Self, gpa: Allocator) void {
            if (self.root) |r| freeSubtree(gpa, r, 0);
            self.root = null;
            self.count = 0;
        }

        fn freeSubtree(gpa: Allocator, node: *Node, depth: usize) void {
            assert(depth < max_depth);
            if (!node.is_leaf) {
                for (0..node.len + 1) |i| {
                    freeSubtree(gpa, node.payload.children[i], depth + 1);
                }
            }
            freeNodeKeys(gpa, node);
            gpa.destroy(node);
        }

        pub fn get(self: *const Self, key: K) ?V {
            var current = self.root orelse return null;
            var depth: usize = 0;
            while (depth < max_depth) : (depth += 1) {
                const pos = searchKeys(current.keys[0..current.len], key);
                if (current.is_leaf) {
                    if (pos.found) return current.payload.values[pos.index];
                    return null;
                }
                const child_idx = if (pos.found) pos.index + 1 else pos.index;
                current = current.payload.children[child_idx];
            }
            unreachable;
        }

        pub fn iterator(self: *const Self) Iterator {
            return self.range(null, null, true);
        }

        /// Returns an ordered iterator over keys in `[start_key, end_key]` (or half-open).
        pub fn range(
            self: *const Self,
            start_key: ?K,
            end_key: ?K,
            inclusive_end: bool,
        ) Iterator {
            var it: Iterator = .{
                .end_key = end_key,
                .inclusive_end = inclusive_end,
            };
            var current = self.root orelse return it;
            if (start_key) |start| {
                while (it.depth < max_depth) {
                    const pos = searchKeys(current.keys[0..current.len], start);
                    if (current.is_leaf) {
                        it.stack_nodes[it.depth] = current;
                        it.stack_indices[it.depth] = @intCast(pos.index);
                        it.depth += 1;
                        return it;
                    }
                    const child_idx = if (pos.found) pos.index + 1 else pos.index;
                    it.stack_nodes[it.depth] = current;
                    it.stack_indices[it.depth] = @intCast(child_idx + 1);
                    it.depth += 1;
                    current = current.payload.children[child_idx];
                }
                unreachable;
            } else {
                while (it.depth < max_depth) {
                    it.stack_nodes[it.depth] = current;
                    it.stack_indices[it.depth] = if (current.is_leaf) 0 else 1;
                    it.depth += 1;
                    if (current.is_leaf) return it;
                    current = current.payload.children[0];
                }
                unreachable;
            }
        }

        pub fn put(
            self: *Self,
            gpa: Allocator,
            tracker: *Tracker,
            key: K,
            value: V,
        ) Allocator.Error!PutResult {
            if (self.root == null) {
                const owned_key = try codec.clone(K, gpa, key);
                errdefer codec.free(K, gpa, owned_key);
                const leaf = try allocNode(gpa, tracker, true);
                leaf.len = 1;
                leaf.keys[0] = owned_key;
                leaf.payload = .{ .values = undefined };
                leaf.payload.values[0] = value;
                self.root = leaf;
                self.count = 1;
                return .{ .replaced = null };
            }

            const res = try insertNode(gpa, tracker, self.root.?, key, value, 0);
            if (res.split) |split| {
                const new_root = try allocNode(gpa, tracker, false);
                new_root.len = 1;
                new_root.keys[0] = split.sep_key;
                new_root.payload = .{ .children = undefined };
                new_root.payload.children[0] = res.node;
                new_root.payload.children[1] = split.right;
                self.root = new_root;
            } else {
                self.root = res.node;
            }
            if (res.replaced == null) self.count += 1;
            return .{ .replaced = res.replaced };
        }

        pub fn delete(
            self: *Self,
            gpa: Allocator,
            tracker: *Tracker,
            key: K,
        ) Allocator.Error!DeleteResult {
            const root = self.root orelse return .{ .removed = null };
            const res = try deleteNode(gpa, tracker, root, key, 0);
            if (res.removed == null) return .{ .removed = null };

            self.count -= 1;
            if (res.node) |node| {
                if (!node.is_leaf and node.len == 0) {
                    self.root = node.payload.children[0];
                    try tracker.recordReplaced(gpa, node, destroyNode);
                } else if (node.is_leaf and node.len == 0) {
                    self.root = null;
                    try tracker.recordReplaced(gpa, node, destroyNode);
                } else {
                    self.root = node;
                }
            } else {
                self.root = null;
            }
            return .{ .removed = res.removed };
        }

        const Split = struct {
            sep_key: K,
            right: *Node,
        };

        const InsertOutcome = struct {
            node: *Node,
            replaced: ?V,
            split: ?Split,
        };

        fn insertNode(
            gpa: Allocator,
            tracker: *Tracker,
            node: *Node,
            key: K,
            value: V,
            depth: usize,
        ) Allocator.Error!InsertOutcome {
            assert(depth < max_depth);
            const pos = searchKeys(node.keys[0..node.len], key);

            if (node.is_leaf) {
                const target = try ensureMutable(gpa, tracker, node);
                if (pos.found) {
                    const old = target.payload.values[pos.index];
                    target.payload.values[pos.index] = value;
                    return .{ .node = target, .replaced = old, .split = null };
                }
                const owned_key = try codec.clone(K, gpa, key);
                if (target.len < max_keys) {
                    shiftRight(K, target.keys[0..], target.len, pos.index);
                    shiftRight(V, target.payload.values[0..], target.len, pos.index);
                    target.keys[pos.index] = owned_key;
                    target.payload.values[pos.index] = value;
                    target.len += 1;
                    return .{ .node = target, .replaced = null, .split = null };
                }

                // Leaf is full: split into left (target) and right.
                var tmp_keys: [max_keys + 1]K = undefined;
                var tmp_vals: [max_keys + 1]V = undefined;
                @memcpy(tmp_keys[0..pos.index], target.keys[0..pos.index]);
                @memcpy(tmp_vals[0..pos.index], target.payload.values[0..pos.index]);
                tmp_keys[pos.index] = owned_key;
                tmp_vals[pos.index] = value;
                @memcpy(tmp_keys[pos.index + 1 ..], target.keys[pos.index..max_keys]);
                @memcpy(tmp_vals[pos.index + 1 ..], target.payload.values[pos.index..max_keys]);

                const mid = (max_keys + 1) / 2;
                const sep_key = try codec.clone(K, gpa, tmp_keys[mid]);
                errdefer codec.free(K, gpa, sep_key);
                const right = try allocNode(gpa, tracker, true);
                right.payload = .{ .values = undefined };
                target.len = @intCast(mid);
                right.len = @intCast(max_keys + 1 - mid);
                @memcpy(target.keys[0..mid], tmp_keys[0..mid]);
                @memcpy(target.payload.values[0..mid], tmp_vals[0..mid]);
                @memcpy(right.keys[0..right.len], tmp_keys[mid..]);
                @memcpy(right.payload.values[0..right.len], tmp_vals[mid..]);

                return .{
                    .node = target,
                    .replaced = null,
                    .split = .{ .sep_key = sep_key, .right = right },
                };
            }

            const child_idx = if (pos.found) pos.index + 1 else pos.index;
            const child_res = try insertNode(
                gpa,
                tracker,
                node.payload.children[child_idx],
                key,
                value,
                depth + 1,
            );
            const target = try ensureMutable(gpa, tracker, node);
            target.payload.children[child_idx] = child_res.node;

            const split = child_res.split orelse {
                return .{ .node = target, .replaced = child_res.replaced, .split = null };
            };

            if (target.len < max_keys) {
                shiftRight(K, target.keys[0..], target.len, child_idx);
                shiftRight(*Node, target.payload.children[0..], target.len + 1, child_idx + 1);
                target.keys[child_idx] = split.sep_key;
                target.payload.children[child_idx + 1] = split.right;
                target.len += 1;
                return .{ .node = target, .replaced = child_res.replaced, .split = null };
            }

            // Internal node is full: promote middle key.
            var tmp_keys: [max_keys + 1]K = undefined;
            var tmp_children: [max_children + 1]*Node = undefined;
            @memcpy(tmp_keys[0..child_idx], target.keys[0..child_idx]);
            tmp_keys[child_idx] = split.sep_key;
            @memcpy(tmp_keys[child_idx + 1 ..], target.keys[child_idx..max_keys]);

            @memcpy(tmp_children[0 .. child_idx + 1], target.payload.children[0 .. child_idx + 1]);
            tmp_children[child_idx + 1] = split.right;
            @memcpy(
                tmp_children[child_idx + 2 ..],
                target.payload.children[child_idx + 1 .. max_children],
            );

            const mid = max_keys / 2;
            const promoted = tmp_keys[mid];
            const right = try allocNode(gpa, tracker, false);
            right.payload = .{ .children = undefined };
            target.len = @intCast(mid);
            right.len = @intCast(max_keys - mid);

            @memcpy(target.keys[0..mid], tmp_keys[0..mid]);
            @memcpy(target.payload.children[0 .. mid + 1], tmp_children[0 .. mid + 1]);
            @memcpy(right.keys[0..right.len], tmp_keys[mid + 1 ..]);
            @memcpy(right.payload.children[0 .. right.len + 1], tmp_children[mid + 1 ..]);

            return .{
                .node = target,
                .replaced = child_res.replaced,
                .split = .{ .sep_key = promoted, .right = right },
            };
        }

        const DeleteOutcome = struct {
            node: ?*Node,
            removed: ?V,
        };

        fn deleteNode(
            gpa: Allocator,
            tracker: *Tracker,
            node: *Node,
            key: K,
            depth: usize,
        ) Allocator.Error!DeleteOutcome {
            assert(depth < max_depth);
            const pos = searchKeys(node.keys[0..node.len], key);

            if (node.is_leaf) {
                if (!pos.found) return .{ .node = node, .removed = null };
                const target = try ensureMutable(gpa, tracker, node);
                const removed = target.payload.values[pos.index];
                codec.free(K, gpa, target.keys[pos.index]);
                shiftLeft(K, target.keys[0..], target.len, pos.index);
                shiftLeft(V, target.payload.values[0..], target.len, pos.index);
                target.len -= 1;
                return .{ .node = target, .removed = removed };
            }

            const child_idx = if (pos.found) pos.index + 1 else pos.index;
            const child_res = try deleteNode(
                gpa,
                tracker,
                node.payload.children[child_idx],
                key,
                depth + 1,
            );
            if (child_res.removed == null) return .{ .node = node, .removed = null };

            const target = try ensureMutable(gpa, tracker, node);
            const updated_child = child_res.node.?;
            target.payload.children[child_idx] = updated_child;

            // Collapse an empty child and mark it replaced so commit reclaims it.
            if (updated_child.len == 0) {
                if (updated_child.is_leaf) {
                    try tracker.recordReplaced(gpa, updated_child, destroyNode);
                    if (target.len == 0) {
                        try tracker.recordReplaced(gpa, target, destroyNode);
                        return .{ .node = null, .removed = child_res.removed };
                    }
                    const key_to_remove = if (child_idx > 0) child_idx - 1 else 0;
                    codec.free(K, gpa, target.keys[key_to_remove]);
                    shiftLeft(K, target.keys[0..], target.len, key_to_remove);
                    shiftLeft(*Node, target.payload.children[0..], target.len + 1, child_idx);
                    target.len -= 1;
                } else {
                    target.payload.children[child_idx] = updated_child.payload.children[0];
                    try tracker.recordReplaced(gpa, updated_child, destroyNode);
                }
            }

            return .{ .node = target, .removed = child_res.removed };
        }

        fn allocNode(gpa: Allocator, tracker: *Tracker, is_leaf: bool) Allocator.Error!*Node {
            const node = try gpa.create(Node);
            errdefer gpa.destroy(node);
            node.* = .{
                .tx_id = tracker.tx_id,
                .is_leaf = is_leaf,
                .len = 0,
                .keys = undefined,
                .payload = undefined,
            };
            try tracker.recordAllocated(gpa, node, destroyNode);
            return node;
        }

        fn ensureMutable(gpa: Allocator, tracker: *Tracker, node: *Node) Allocator.Error!*Node {
            if (node.tx_id == tracker.tx_id) return node;
            try tracker.allocated.ensureUnusedCapacity(gpa, 1);
            try tracker.replaced.ensureUnusedCapacity(gpa, 1);
            const copy = try gpa.create(Node);
            errdefer gpa.destroy(copy);
            copy.* = node.*;
            copy.tx_id = tracker.tx_id;
            if (comptime codec.hasAllocations(K)) {
                var cloned: usize = 0;
                errdefer for (copy.keys[0..cloned]) |k| codec.free(K, gpa, k);
                for (0..copy.len) |i| {
                    copy.keys[i] = try codec.clone(K, gpa, node.keys[i]);
                    cloned = i + 1;
                }
            }
            tracker.allocated.appendAssumeCapacity(.{ .ptr = copy, .destroy = destroyNode });
            tracker.replaced.appendAssumeCapacity(.{ .ptr = node, .destroy = destroyNode });
            return copy;
        }

        const SearchResult = struct {
            index: usize,
            found: bool,
        };

        fn searchKeys(keys: []const K, needle: K) SearchResult {
            // Branchless linear scan for small scalar key arrays avoids branch mispredictions.
            if (comptime @typeInfo(K) == .int) {
                var idx: usize = 0;
                for (keys) |k| {
                    idx += @intFromBool(k < needle);
                }
                const found = idx < keys.len and keys[idx] == needle;
                return .{ .index = idx, .found = found };
            }
            var lo: usize = 0;
            var hi: usize = keys.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                switch (codec.order(K, keys[mid], needle)) {
                    .lt => lo = mid + 1,
                    .gt => hi = mid,
                    .eq => return .{ .index = mid, .found = true },
                }
            }
            return .{ .index = lo, .found = false };
        }
    };
}

fn shiftRight(comptime T: type, buf: []T, len: usize, idx: usize) void {
    var i = len;
    while (i > idx) : (i -= 1) {
        buf[i] = buf[i - 1];
    }
}

fn shiftLeft(comptime T: type, buf: []T, len: usize, idx: usize) void {
    var i = idx;
    while (i + 1 < len) : (i += 1) {
        buf[i] = buf[i + 1];
    }
}

const testing = std.testing;

test "cow btree insert, range, delete, and snapshot isolation" {
    const Tree = BTree(u64, u64);
    var collector: epoch.Epoch = .init();
    defer collector.deinit(testing.allocator);

    var live: Tree = .{};
    defer live.deinitNodes(testing.allocator);

    // Commit 100 entries in tx 1.
    var tx1: Tracker = .init(1);
    defer tx1.deinit(testing.allocator);
    for (0..100) |i| {
        const k: u64 = @intCast((i * 37) % 100);
        _ = try live.put(testing.allocator, &tx1, k, k * 10);
    }
    try tx1.commit(testing.allocator, &collector);

    // Take an immutable snapshot before tx 2.
    const snap = live;

    // Start tx 2, mutate, then roll back.
    var working = live;
    var tx2: Tracker = .init(2);
    defer tx2.deinit(testing.allocator);
    _ = try working.put(testing.allocator, &tx2, 5, 9999);
    _ = try working.delete(testing.allocator, &tx2, 10);
    try testing.expectEqual(@as(u64, 9999), working.get(5).?);
    try testing.expect(working.get(10) == null);
    // Snapshot still sees old values.
    try testing.expectEqual(@as(u64, 50), snap.get(5).?);
    try testing.expectEqual(@as(u64, 100), snap.get(10).?);
    tx2.rollback(testing.allocator);

    // Range query [20, 25].
    var it = live.range(20, 25, true);
    var expected: u64 = 20;
    while (it.next()) |item| {
        try testing.expectEqual(expected, item.key);
        try testing.expectEqual(expected * 10, item.value);
        expected += 1;
    }
    try testing.expectEqual(@as(u64, 26), expected);

    // Delete half in tx 3 and commit.
    var tx3: Tracker = .init(3);
    defer tx3.deinit(testing.allocator);
    for (0..50) |i| {
        const res = try live.delete(testing.allocator, &tx3, @intCast(i * 2));
        try testing.expect(res.removed != null);
    }
    try tx3.commit(testing.allocator, &collector);
    collector.advanceAndReclaim(testing.allocator);

    try testing.expectEqual(@as(u32, 50), live.count);
    for (0..100) |i| {
        const k: u64 = @intCast(i);
        if (i % 2 == 0) {
            try testing.expect(live.get(k) == null);
        } else {
            try testing.expectEqual(k * 10, live.get(k).?);
        }
    }
}
