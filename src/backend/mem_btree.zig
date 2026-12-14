//! In-memory CoW B-tree backend with Epoch-Based RCU reclamation.
//!
//! Each table maintains a primary B-tree (`Pk -> *const Doc`), one B-tree per
//! unique index (`Field -> Pk`), and one composite B-tree per non-unique index
//! (`(Field, Pk) -> void`). All trees are updated copy-on-write and published
//! atomically via a single root pointer swap.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const codec = @import("../codec.zig");
const btree = @import("btree.zig");
const epoch = @import("epoch.zig");

pub const zero_copy = true;
pub const Epoch = epoch.Epoch;
pub const Guard = epoch.Guard;
pub const Tracker = btree.Tracker;

pub fn TableState(comptime TableDesc: type) type {
    const Doc = TableDesc.Document;
    const Pk = TableDesc.Pk;
    const PrimaryTree = btree.BTree(Pk, *const Doc);
    const UniqueTrees = UniqueTreesType(TableDesc);
    const IndexTrees = IndexTreesType(TableDesc);

    return struct {
        primary: PrimaryTree = .{},
        uniques: UniqueTrees = initTrees(UniqueTrees),
        indexes: IndexTrees = initTrees(IndexTrees),

        const Self = @This();
        pub const Document = Doc;
        pub const Key = Pk;
        pub const Desc = TableDesc;

        pub const RangeIterator = struct {
            inner: PrimaryTree.Iterator,

            pub fn next(it: *RangeIterator) ?*const Doc {
                const item = it.inner.next() orelse return null;
                return item.value;
            }
        };

        pub fn IndexIterator(comptime field: TableDesc.Field) type {
            const F = @FieldType(Doc, @tagName(field));
            const Comp = CompositeKey(F, Pk);
            const Tree = btree.BTree(Comp, void);
            return struct {
                inner: Tree.Iterator,
                primary: *const PrimaryTree,
                target: F,

                pub fn next(it: *@This()) ?*const Doc {
                    const item = it.inner.next() orelse return null;
                    if (!codec.eql(F, item.key.val, it.target)) return null;
                    return it.primary.get(item.key.pk).?;
                }
            };
        }

        pub fn count(state: *const Self) u32 {
            return state.primary.count;
        }

        pub fn get(state: *const Self, pk: Pk) ?*const Doc {
            return state.primary.get(pk);
        }

        pub fn by(
            state: *const Self,
            comptime field: TableDesc.Field,
            key: @FieldType(Doc, @tagName(field)),
        ) ?*const Doc {
            comptime {
                if (!TableDesc.isUnique(field)) {
                    @compileError("zdb: field `" ++ @tagName(field) ++ "` is not a unique index");
                }
            }
            const pk = @field(state.uniques, @tagName(field)).get(key) orelse return null;
            return state.primary.get(pk).?;
        }

        pub fn iterator(state: *const Self) RangeIterator {
            return .{ .inner = state.primary.iterator() };
        }

        pub fn range(
            state: *const Self,
            start_pk: ?Pk,
            end_pk: ?Pk,
            inclusive_end: bool,
        ) RangeIterator {
            return .{ .inner = state.primary.range(start_pk, end_pk, inclusive_end) };
        }

        /// Prefix scan for `[]const u8` primary keys.
        pub fn prefix(state: *const Self, key_prefix: []const u8) PrefixIterator {
            comptime {
                if (Pk != []const u8) {
                    @compileError("zdb: prefix() requires a `[]const u8` primary key");
                }
            }
            return .{
                .inner = state.primary.range(key_prefix, null, true),
                .key_prefix = key_prefix,
            };
        }

        pub const PrefixIterator = struct {
            inner: PrimaryTree.Iterator,
            key_prefix: []const u8,

            pub fn next(it: *PrefixIterator) ?*const Doc {
                const item = it.inner.next() orelse return null;
                if (!std.mem.startsWith(u8, item.key, it.key_prefix)) return null;
                return item.value;
            }
        };

        /// Ordered iterator over all documents matching a non-unique index value.
        pub fn find(
            state: *const Self,
            comptime field: TableDesc.Field,
            key: @FieldType(Doc, @tagName(field)),
        ) IndexIterator(field) {
            comptime {
                if (!TableDesc.isIndexed(field)) {
                    @compileError("zdb: field `" ++ @tagName(field) ++ "` is not indexed");
                }
            }
            const F = @FieldType(Doc, @tagName(field));
            const Comp = CompositeKey(F, Pk);
            const tree = &@field(state.indexes, @tagName(field));
            const start: Comp = .{ .val = key, .pk = minKeyValue(Pk) };
            return .{
                .inner = tree.range(start, null, true),
                .primary = &state.primary,
                .target = key,
            };
        }

        pub fn checkUnique(state: *const Self, doc: *const Doc) error{UniqueViolation}!void {
            const pk = TableDesc.pkOf(doc);
            inline for (TableDesc.unique_fields) |fname| {
                const tree = &@field(state.uniques, fname);
                if (tree.get(@field(doc, fname))) |owner_pk| {
                    if (!codec.eql(Pk, owner_pk, pk)) return error.UniqueViolation;
                }
            }
        }

        /// Inserts or replaces `doc` in a single fused allocation using CoW tracking.
        pub fn put(
            state: *Self,
            gpa: Allocator,
            tracker: *Tracker,
            doc: Doc,
        ) (Allocator.Error || error{UniqueViolation})!void {
            try state.checkUnique(&doc);
            const box = try codec.allocBox(Doc, gpa, doc);
            try state.putBox(gpa, tracker, box);
        }

        /// Takes ownership of an already-packed `owned` document and stores it in a fused box.
        pub fn putOwned(
            state: *Self,
            gpa: Allocator,
            tracker: *Tracker,
            owned: Doc,
        ) (Allocator.Error || error{UniqueViolation})!void {
            defer codec.free(Doc, gpa, owned);
            try state.put(gpa, tracker, owned);
        }

        fn putBox(
            state: *Self,
            gpa: Allocator,
            tracker: *Tracker,
            box: *Doc,
        ) Allocator.Error!void {
            tracker.allocated.append(gpa, .{ .ptr = box, .destroy = destroyDocBox }) catch |err| {
                destroyDocBox(gpa, box);
                return err;
            };

            const pk = TableDesc.pkOf(box);
            const res = try state.primary.put(gpa, tracker, pk, box);

            if (res.replaced) |old_box| {
                try state.reindex(gpa, tracker, old_box, box);
                try tracker.replaced.append(gpa, .{
                    .ptr = @constCast(old_box),
                    .destroy = destroyDocBox,
                });
            } else {
                try state.indexInsert(gpa, tracker, box);
            }
        }

        pub fn delete(
            state: *Self,
            gpa: Allocator,
            tracker: *Tracker,
            pk: Pk,
        ) Allocator.Error!bool {
            const res = try state.primary.delete(gpa, tracker, pk);
            const old_box = res.removed orelse return false;
            try state.indexRemove(gpa, tracker, old_box);
            try tracker.replaced.append(gpa, .{
                .ptr = @constCast(old_box),
                .destroy = destroyDocBox,
            });
            return true;
        }

        pub fn deinitAll(state: *Self, gpa: Allocator) void {
            var it = state.primary.iterator();
            while (it.next()) |item| {
                destroyDocBox(gpa, @constCast(item.value));
            }
            state.primary.deinitNodes(gpa);
            inline for (TableDesc.unique_fields) |fname| {
                @field(state.uniques, fname).deinitNodes(gpa);
            }
            inline for (TableDesc.index_fields) |fname| {
                @field(state.indexes, fname).deinitNodes(gpa);
            }
        }

        fn destroyDocBox(gpa: Allocator, ptr: *anyopaque) void {
            const box: *Doc = @ptrCast(@alignCast(ptr));
            codec.freeBox(Doc, gpa, box);
        }

        fn indexInsert(state: *Self, gpa: Allocator, tracker: *Tracker, doc: *const Doc) !void {
            const pk = TableDesc.pkOf(doc);
            inline for (TableDesc.unique_fields) |fname| {
                _ = try @field(state.uniques, fname).put(gpa, tracker, @field(doc, fname), pk);
            }
            inline for (TableDesc.index_fields) |fname| {
                _ = try @field(state.indexes, fname).put(
                    gpa,
                    tracker,
                    .{ .val = @field(doc, fname), .pk = pk },
                    {},
                );
            }
        }

        fn reindex(
            state: *Self,
            gpa: Allocator,
            tracker: *Tracker,
            old_doc: *const Doc,
            new_doc: *const Doc,
        ) !void {
            const old_pk = TableDesc.pkOf(old_doc);
            const new_pk = TableDesc.pkOf(new_doc);

            // B-trees own their keys, so unchanged indexed fields need zero work.
            inline for (TableDesc.unique_fields) |fname| {
                const Field = @FieldType(Doc, fname);
                const old_key = @field(old_doc, fname);
                const new_key = @field(new_doc, fname);
                if (!codec.eql(Field, old_key, new_key)) {
                    const tree = &@field(state.uniques, fname);
                    const del = try tree.delete(gpa, tracker, old_key);
                    assert(del.removed != null);
                    _ = try tree.put(gpa, tracker, new_key, new_pk);
                }
            }

            inline for (TableDesc.index_fields) |fname| {
                const Field = @FieldType(Doc, fname);
                const old_key = @field(old_doc, fname);
                const new_key = @field(new_doc, fname);
                if (!codec.eql(Field, old_key, new_key)) {
                    const tree = &@field(state.indexes, fname);
                    const del = try tree.delete(gpa, tracker, .{ .val = old_key, .pk = old_pk });
                    assert(del.removed != null);
                    _ = try tree.put(gpa, tracker, .{ .val = new_key, .pk = new_pk }, {});
                }
            }
        }

        fn indexRemove(state: *Self, gpa: Allocator, tracker: *Tracker, doc: *const Doc) !void {
            const pk = TableDesc.pkOf(doc);
            inline for (TableDesc.unique_fields) |fname| {
                const del = try @field(state.uniques, fname).delete(gpa, tracker, @field(doc, fname));
                assert(del.removed != null);
            }
            inline for (TableDesc.index_fields) |fname| {
                const del = try @field(state.indexes, fname).delete(
                    gpa,
                    tracker,
                    .{ .val = @field(doc, fname), .pk = pk },
                );
                assert(del.removed != null);
            }
        }
    };
}

pub fn CompositeKey(comptime V: type, comptime Pk: type) type {
    return struct {
        val: V,
        pk: Pk,
    };
}

fn UniqueTreesType(comptime TableDesc: type) type {
    const Doc = TableDesc.Document;
    const Pk = TableDesc.Pk;
    const fields = TableDesc.unique_fields;
    var names: [fields.len][:0]const u8 = undefined;
    var types: [fields.len]type = undefined;
    for (fields, 0..) |fname, i| {
        names[i] = fname ++ "";
        types[i] = btree.BTree(@FieldType(Doc, fname), Pk);
    }
    const final_names = names;
    const final_types = types;
    return @Struct(.auto, null, &final_names, &final_types, &@splat(.{}));
}

fn IndexTreesType(comptime TableDesc: type) type {
    const Doc = TableDesc.Document;
    const Pk = TableDesc.Pk;
    const fields = TableDesc.index_fields;
    var names: [fields.len][:0]const u8 = undefined;
    var types: [fields.len]type = undefined;
    for (fields, 0..) |fname, i| {
        names[i] = fname ++ "";
        types[i] = btree.BTree(CompositeKey(@FieldType(Doc, fname), Pk), void);
    }
    const final_names = names;
    const final_types = types;
    return @Struct(.auto, null, &final_names, &final_types, &@splat(.{}));
}

fn initTrees(comptime Trees: type) Trees {
    var result: Trees = undefined;
    inline for (@typeInfo(Trees).@"struct".field_names) |fname| {
        @field(result, fname) = .{};
    }
    return result;
}

fn minKeyValue(comptime K: type) K {
    return switch (@typeInfo(K)) {
        .bool => false,
        .int => std.math.minInt(K),
        .float => -std.math.inf(K),
        .@"enum" => |info| @fromBackingInt(std.math.minInt(info.tag_type)),
        .optional => null,
        .pointer => &.{},
        .array => |info| @splat(minKeyValue(info.child)),
        else => comptime unreachable,
    };
}

const testing = std.testing;
const schema = @import("../schema.zig");

test "mem_btree table supports unique, non-unique, and prefix scans" {
    const Role = enum(u8) { member, admin };
    const User = struct {
        slug: []const u8,
        email: []const u8,
        role: Role = .member,
    };
    const UsersDesc = schema.Table(User, .{
        .pk = .slug,
        .unique = .{.email},
        .index = .{.role},
    });

    var collector: Epoch = .init();
    defer collector.deinit(testing.allocator);

    var state: TableState(UsersDesc) = .{};
    defer state.deinitAll(testing.allocator);

    var tx1: Tracker = .init(1);
    defer tx1.deinit(testing.allocator);
    try state.put(testing.allocator, &tx1, .{ .slug = "org:alice", .email = "a@x", .role = .admin });
    try state.put(testing.allocator, &tx1, .{ .slug = "org:bob", .email = "b@x", .role = .admin });
    try state.put(testing.allocator, &tx1, .{ .slug = "usr:carol", .email = "c@x", .role = .member });
    try testing.expectError(
        error.UniqueViolation,
        state.put(testing.allocator, &tx1, .{ .slug = "usr:dave", .email = "a@x", .role = .member }),
    );
    try tx1.commit(testing.allocator, &collector);

    try testing.expectEqualStrings("a@x", state.get("org:alice").?.email);
    try testing.expectEqualStrings("org:bob", state.by(.email, "b@x").?.slug);

    var admins = state.find(.role, .admin);
    try testing.expectEqualStrings("org:alice", admins.next().?.slug);
    try testing.expectEqualStrings("org:bob", admins.next().?.slug);
    try testing.expect(admins.next() == null);

    var orgs = state.prefix("org:");
    try testing.expectEqualStrings("org:alice", orgs.next().?.slug);
    try testing.expectEqualStrings("org:bob", orgs.next().?.slug);
    try testing.expect(orgs.next() == null);

    var tx2: Tracker = .init(2);
    defer tx2.deinit(testing.allocator);
    try testing.expect(try state.delete(testing.allocator, &tx2, "org:alice"));
    try tx2.commit(testing.allocator, &collector);
    collector.advanceAndReclaim(testing.allocator);

    try testing.expect(state.get("org:alice") == null);
    try testing.expect(state.by(.email, "a@x") == null);
    try testing.expectEqual(@as(u32, 2), state.count());
}
