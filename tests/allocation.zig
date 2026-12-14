//! Exhaustive OOM injection tests using `std.testing.FailingAllocator`.
//! Verifies zero memory leaks and intact state on allocation failure at every step.

const std = @import("std");
const testing = std.testing;
const zdb = @import("zdb");

const Item = struct {
    id: u64,
    slug: []const u8,
    group: u8 = 0,
    score: u32 = 0,
    tags: []const []const u8 = &.{},
};

const Schema = struct {
    items: zdb.Table(Item, .{
        .unique = .{.slug},
        .index = .{.group},
    }),
};

const MemDb = zdb.Db(Schema, .{
    .storage = zdb.MemoryStorage,
    .concurrency = .single,
    .durability = .sync,
});

test "oom injection during put, patch, delete, tx, and checkpoint leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var storage: zdb.MemoryStorage = .init(gpa, .{});
            defer storage.deinit();

            var db = try MemDb.open({}, gpa, &storage, .{});
            defer db.deinit();

            try db.table(.items).put(.{
                .id = 1,
                .slug = "alpha",
                .group = 1,
                .score = 10,
                .tags = &.{ "a", "b" },
            });
            try db.table(.items).put(.{
                .id = 2,
                .slug = "beta",
                .group = 1,
                .score = 20,
                .tags = &.{"c"},
            });
            _ = try db.table(.items).patch(1, .{ .score = 99 });

            {
                var tx = try db.begin();
                defer tx.deinit();
                try tx.table(.items).put(.{ .id = 3, .slug = "gamma", .group = 2, .score = 30 });
                _ = try tx.table(.items).delete(2);
                try tx.commit();
            }

            try db.checkpoint();
        }
    }.run, .{});
}

test "oom injection during recovery from snapshot and WAL leaks nothing" {
    var storage: zdb.MemoryStorage = .init(testing.allocator, .{});
    defer storage.deinit();

    {
        var db = try MemDb.open({}, testing.allocator, &storage, .{});
        defer db.deinit();
        try db.table(.items).put(.{ .id = 1, .slug = "one", .group = 1, .score = 1 });
        try db.table(.items).put(.{ .id = 2, .slug = "two", .group = 2, .score = 2 });
        try db.checkpoint();
        _ = try db.table(.items).patch(1, .{ .score = 77 });
        try db.table(.items).put(.{ .id = 3, .slug = "three", .group = 1, .score = 3 });
        _ = try db.table(.items).delete(2);
    }

    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, store: *zdb.MemoryStorage) !void {
            var db = try MemDb.open({}, gpa, store, .{});
            defer db.deinit();
            try testing.expectEqual(@as(u32, 2), db.table(.items).count());
            try testing.expectEqual(@as(u32, 77), db.table(.items).get(1).?.score);
        }
    }.run, .{&storage});
}

test "live database stays consistent if an individual put hits OOM" {
    var storage: zdb.MemoryStorage = .init(testing.allocator, .{});
    defer storage.deinit();

    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const gpa = failing.allocator();

    var db = try MemDb.open({}, gpa, &storage, .{});
    defer db.deinit();

    try db.table(.items).put(.{ .id = 1, .slug = "stable", .group = 1, .score = 5 });

    // Force next allocation to fail during a second put.
    failing.fail_index = failing.alloc_index;
    try testing.expectError(
        error.OutOfMemory,
        db.table(.items).put(.{ .id = 2, .slug = "doomed", .group = 2, .score = 9 }),
    );
    failing.fail_index = std.math.maxInt(usize);

    // First record must still be intact and usable.
    try testing.expectEqual(@as(u32, 1), db.table(.items).count());
    try testing.expectEqual(@as(u32, 5), db.table(.items).get(1).?.score);
    try testing.expectEqual(@as(u64, 1), db.table(.items).by(.slug, "stable").?.id);
}
